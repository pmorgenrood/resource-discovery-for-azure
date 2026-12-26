#Requires -Version 7.0
# =============================================================================
# ConsumptionDataCheck.Tests.ps1
#
# The up-front consumption data check (Functions/Common.Functions.ps1): when
# consumption is requested, a run must not start unless every in-scope
# subscription returns at least one usage row with a quantity above zero for
# the billing phase's window. Get-UsageAggregates returns no error and zero rows
# for an identity without Microsoft.Commerce/UsageAggregates/read, so the check
# must prove values came back rather than trust "no error".
#
# The Az cmdlets are replaced by local stub functions and Pester mocks, so the
# tests run offline and without the Az modules installed.
# =============================================================================

BeforeAll {
    $env:RDA_AZPS_STANDINS = Join-Path $PSScriptRoot 'Helpers/AzPsStandIns.ps1'
    $script:RepoRoot = Split-Path $PSScriptRoot -Parent
    . (Join-Path $script:RepoRoot 'Functions/Common.Functions.ps1')

    # These tests replace Azure with Pester mocks, which exist only in this
    # runspace, so the up-front checks run one subscription at a time here.
    # UpFrontChecksParallel.Tests.ps1 covers the parallel path.
    $script:PSDefaultParameterValues = @{
        'Test-SubscriptionRoleAccessAll:ThrottleLimit' = 1
        'Invoke-ConsumptionDataCheck:ThrottleLimit'    = 1
    }

    foreach ($Fn in @('Get-ConsumptionWindow', 'Get-ConsumptionCheckVerdict', 'Invoke-ConsumptionValueProbe', 'Invoke-ConsumptionDataCheck', 'Write-ConsumptionDataCheckReport'))
    {
        if (-not (Get-Command $Fn -CommandType Function -ErrorAction SilentlyContinue))
        {
            throw "Expected function '$Fn' to be defined by Functions/Common.Functions.ps1."
        }
    }

    # Stubs so the mocks below have a command to replace when Az is absent.
    function Get-UsageAggregates { param($ReportedStartTime, $ReportedEndTime, $AggregationGranularity, $ShowDetails, $ContinuationToken) }
    function Set-AzContext { param($Subscription, $Context, $Scope) }
    function Get-AzContext { param() }
    function Invoke-AzRestMethod { param($Method, $Path, $Payload) }

    function New-UsagePage
    {
        param([object[]]$Quantities = @(), [string]$Token = $null)
        [pscustomobject]@{
            UsageAggregations = @($Quantities | ForEach-Object { [pscustomobject]@{ Properties = [pscustomobject]@{ Quantity = $_ } } })
            ContinuationToken = $Token
        }
    }

    function New-ResourceCountResponse
    {
        param([hashtable]$Counts)
        $Rows = @($Counts.GetEnumerator() | Where-Object { $_.Value -gt 0 } | ForEach-Object { @{ subscriptionId = $_.Key; ResourceCount = $_.Value } })
        [pscustomobject]@{ StatusCode = 200; Content = (@{ data = $Rows } | ConvertTo-Json -Depth 4) }
    }

    # The status is there on PowerShell 7.0 too (Helpers/StatusHttpException.ps1).
    . (Join-Path $PSScriptRoot 'Helpers/StatusHttpException.ps1')
    function New-StatusException
    {
        param([string]$Message, [System.Net.HttpStatusCode]$Status)
        New-TestStatusHttpException -Message $Message -Status $Status
    }

    # Shaped like Hyak.Common.CloudException: status under .Response.StatusCode.
    function New-CloudShapedException
    {
        param([string]$Message, [System.Net.HttpStatusCode]$Status)
        $Ex = [System.Exception]::new($Message)
        $Ex | Add-Member -NotePropertyName Response -NotePropertyValue ([pscustomobject]@{ StatusCode = $Status })
        $Ex
    }

    $script:Window = Get-ConsumptionWindow -Now ([datetime]'2026-10-26T10:00:00')
}

Describe 'Get-ConsumptionWindow' {
    It 'is the billing phase window: midnight 31 days ago to midnight yesterday of the clock''s date' {
        $W = Get-ConsumptionWindow -Now ([datetime]'2026-10-26T15:30:00')
        $W.Start | Should -Be ([datetime]'2026-09-25T00:00:00')
        $W.End | Should -Be ([datetime]'2026-10-25T00:00:00')
    }

    It 'returns Kind=Unspecified, equal to what the earlier .DateTime strings converted to' {
        $Now = [datetime]::SpecifyKind([datetime]'2026-10-26T15:30:00', [System.DateTimeKind]::Local)
        $W = Get-ConsumptionWindow -Now $Now
        $W.Start.Kind | Should -Be ([System.DateTimeKind]::Unspecified)
        $W.End.Kind | Should -Be ([System.DateTimeKind]::Unspecified)

        $EnUs = [System.Globalization.CultureInfo]::GetCultureInfo('en-US')
        $Old = $Now.AddDays(-31).Date.ToString('F', $EnUs)
        $Converted = [System.Management.Automation.LanguagePrimitives]::ConvertTo($Old, [datetime], $EnUs)
        $W.Start.Ticks | Should -Be $Converted.Ticks
        $W.Start.Kind | Should -Be $Converted.Kind
    }

    It 'is the window of the whole run: ResourceInventory.ps1 computes it once, before the up-front check, and the consumption phase reuses it' {
        $Tokens = $null
        $Errors = $null
        $Ast = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $script:RepoRoot 'ResourceInventory.ps1'), [ref]$Tokens, [ref]$Errors)
        $Calls = @($Ast.FindAll({ param($N) $N -is [System.Management.Automation.Language.CommandAst] -and $N.GetCommandName() -eq 'Get-ConsumptionWindow' }, $true))
        $Calls.Count | Should -Be 1
        $Setup = @($Ast.FindAll({ param($N) $N -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $N.Name -eq 'RunInventorySetup' }, $true))[0]
        $Setup.Extent.StartOffset | Should -BeLessThan $Calls[0].Extent.StartOffset
        $Setup.Extent.EndOffset | Should -BeGreaterThan $Calls[0].Extent.EndOffset
        $Check = @($Setup.FindAll({ param($N) $N -is [System.Management.Automation.Language.CommandAst] -and $N.GetCommandName() -eq 'Invoke-ConsumptionDataCheck' }, $true))
        $Check.Count | Should -Be 1
        $Check[0].Extent.Text | Should -Match '-Window \$script:ConsumptionWindow'
        $Check[0].Extent.StartOffset | Should -BeGreaterThan $Calls[0].Extent.StartOffset
        $Text = Get-Content -Path (Join-Path $script:RepoRoot 'ResourceInventory.ps1') -Raw
        $Text | Should -Not -Match 'AddDays\(-31\)\.Date'
    }
}

Describe 'Passing the consumption window to child runs' {
    It 'writes the window as invariant yyyy-MM-dd strings, whatever the host culture' {
        $Saved = [System.Threading.Thread]::CurrentThread.CurrentCulture
        try
        {
            [System.Threading.Thread]::CurrentThread.CurrentCulture = [System.Globalization.CultureInfo]::GetCultureInfo('th-TH')
            $Arg = ConvertTo-ConsumptionWindowArgument -Window (Get-ConsumptionWindow -Now ([datetime]'2026-10-27T23:59:00'))
        }
        finally { [System.Threading.Thread]::CurrentThread.CurrentCulture = $Saved }
        $Arg.ConsumptionWindowStart | Should -Be '2026-09-26'
        $Arg.ConsumptionWindowEnd | Should -Be '2026-10-26'
    }

    It 'reads them back as the same window (midnights, Kind=Unspecified)' {
        $Window = Get-ConsumptionWindow -Now ([datetime]'2026-10-27T23:59:00')
        $Arg = ConvertTo-ConsumptionWindowArgument -Window $Window
        $Back = ConvertFrom-ConsumptionWindowArgument -Start $Arg.ConsumptionWindowStart -End $Arg.ConsumptionWindowEnd
        $Back.Start | Should -Be $Window.Start
        $Back.End | Should -Be $Window.End
        $Back.Start.Kind | Should -Be ([System.DateTimeKind]::Unspecified)
        $Back.End.Kind | Should -Be ([System.DateTimeKind]::Unspecified)
    }

    It 'returns nothing for a missing or invalid value (<Start> / <End>)' -TestCases @(
        @{ Start = ''; End = '' }
        @{ Start = '2026-09-26'; End = '' }
        @{ Start = ''; End = '2026-10-26' }
        @{ Start = '2026-02-30'; End = '2026-03-30' }
        @{ Start = '26-09-2026'; End = '2026-10-26' }
        @{ Start = '2026-09-26T00:00:00'; End = '2026-10-26' }
        @{ Start = '2026-10-27'; End = '2026-10-26' }
    ) {
        param($Start, $End)
        ConvertFrom-ConsumptionWindowArgument -Start $Start -End $End | Should -BeNullOrEmpty
    }
}

Describe 'Run-AllSubscriptions.ps1 passes one consumption window to every subscription' {
    BeforeAll {
        $script:Parsed = @{}
        foreach ($File in @('Run-AllSubscriptions.ps1', 'Run-AllSubscriptions.Stream.ps1'))
        {
            $Tokens = $null
            $Errors = $null
            $script:Parsed[$File] = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $script:RepoRoot $File), [ref]$Tokens, [ref]$Errors)
        }
        # Runs the top-level statements of $File from the one matching $From to
        # the one matching $To, and returns the $InventoryPassthrough they build.
        function Invoke-PassthroughStatements
        {
            param([string]$File, [string]$From, [string]$To, [hashtable]$Variables)
            $Top = @($script:Parsed[$File].EndBlock.Statements)
            $First = @(0..($Top.Count - 1) | Where-Object { $Top[$_].Extent.Text -match $From })[0]
            $Last = @(0..($Top.Count - 1) | Where-Object { $_ -gt $First -and $Top[$_].Extent.Text -match $To })[0]
            if ($null -eq $First -or $null -eq $Last) { throw ('Statements not found in {0}.' -f $File) }
            $Text = (@($Top[$First..$Last] | ForEach-Object { $_.Extent.Text }) -join "`n") + "`n`$InventoryPassthrough"
            $Block = [scriptblock]::Create('param($Vars) foreach ($K in $Vars.Keys) { Set-Variable -Name $K -Value $Vars[$K] }' + "`n" + $Text)
            return (& $Block $Variables)
        }
    }

    It 'every ResourceInventory.ps1 call site (sequential, parallel with one subscription, stream worker) splats $InventoryPassthrough' {
        $Sites = foreach ($File in $script:Parsed.Keys)
        {
            $script:Parsed[$File].FindAll({ param($N) $N -is [System.Management.Automation.Language.CommandAst] -and $N.Extent.Text -match "^& \(Join-Path [^)]+ .ResourceInventory\.ps1.\)" }, $true) |
                ForEach-Object { [pscustomobject]@{ File = $File; Text = $_.Extent.Text } }
        }
        @($Sites | Where-Object { $_.File -eq 'Run-AllSubscriptions.ps1' }).Count | Should -Be 2
        @($Sites | Where-Object { $_.File -eq 'Run-AllSubscriptions.Stream.ps1' }).Count | Should -Be 1
        foreach ($Site in $Sites) { $Site.Text | Should -Match '@InventoryPassthrough' }
    }

    It 'adds the checked window to the wrapper''s $InventoryPassthrough' {
        $Window = Get-ConsumptionWindow -Now ([datetime]'2026-10-27T23:59:00')
        $Pass = Invoke-PassthroughStatements -File 'Run-AllSubscriptions.ps1' -From '^\$InventoryPassthrough = @\{\}' -To 'ConsumptionWindowEnd' -Variables @{ ConsumptionWindow = $Window; ConcurrencyLimit = 6 }
        $Pass['ConsumptionWindowStart'] | Should -Be '2026-09-26'
        $Pass['ConsumptionWindowEnd'] | Should -Be '2026-10-26'
    }

    It 'gives the window to every parallel worker, which adds it to its own $InventoryPassthrough' {
        $Worker = @($script:Parsed['Run-AllSubscriptions.ps1'].FindAll({ param($N) $N -is [System.Management.Automation.Language.AssignmentStatementAst] -and $N.Left.Extent.Text -eq '$WorkerArgs' }, $true))
        $Worker.Count | Should -Be 1
        $Worker[0].Right.Extent.Text | Should -Match 'ConsumptionWindowStart\s*=\s*\$ConsumptionWindowArgs\.ConsumptionWindowStart'
        $Worker[0].Right.Extent.Text | Should -Match 'ConsumptionWindowEnd\s*=\s*\$ConsumptionWindowArgs\.ConsumptionWindowEnd'
        $Params = @($script:Parsed['Run-AllSubscriptions.Stream.ps1'].ParamBlock.Parameters | ForEach-Object { $_.Name.VariablePath.UserPath })
        $Params | Should -Contain 'ConsumptionWindowStart'
        $Params | Should -Contain 'ConsumptionWindowEnd'
        $Pass = Invoke-PassthroughStatements -File 'Run-AllSubscriptions.Stream.ps1' -From '^\$InventoryPassthrough = @\{\}' -To 'ConsumptionWindowEnd' -Variables @{ ConsumptionWindowStart = '2026-09-26'; ConsumptionWindowEnd = '2026-10-26'; ConcurrencyLimit = 6 }
        $Pass['ConsumptionWindowStart'] | Should -Be '2026-09-26'
        $Pass['ConsumptionWindowEnd'] | Should -Be '2026-10-26'
    }
}

Describe 'Consumption phase (GetResorceConsumption in ResourceInventory.ps1)' {
    BeforeAll {
        $Tokens = $null
        $Errors = $null
        $Ast = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $script:RepoRoot 'ResourceInventory.ps1'), [ref]$Tokens, [ref]$Errors)
        $Fn = @($Ast.FindAll({ param($N) $N -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $N.Name -eq 'GetResorceConsumption' }, $true))
        if ($Fn.Count -ne 1) { throw 'GetResorceConsumption was not found in ResourceInventory.ps1.' }
        $script:CollectionAst = $Fn[0]
        . ([scriptblock]::Create($Fn[0].Extent.Text))
        # Get-ReportFolderName, which the lifted function calls for the folder name.
        $Helper = @($Ast.FindAll({ param($N) $N -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $N.Name -eq 'Get-ReportFolderName' }, $true))
        if ($Helper.Count -ne 1) { throw 'Get-ReportFolderName was not found in ResourceInventory.ps1.' }
        . ([scriptblock]::Create($Helper[0].Extent.Text))
        # Get-RdaErrorFacts and the other helpers ResourceInventory.ps1 dot-sources at its start.
        . (Join-Path $script:RepoRoot 'Functions/ResourceInventory.Functions.ps1')
        function Test-DataPlaneAuthReady { param($Phase) $true }

        # The real helper's marked timeout, made once and shared by the cases below.
        # Wait-Event is a slow cmdlet that honours stop requests; a 5 s wait given
        # 0.3 s is only a way to get the helper's real timeout exception. The compiled
        # cmdlet in NetworkResilience.Tests.ps1 is the test that models a call that
        # ignores a stop request. The wait below lets the given-up call end before any
        # case runs, so it cannot hold a runspace during them.
        $StuckBefore = Get-RdaStuckCallCount -Kind Runspace
        $SavedBoundedCalls = $env:RDA_BOUNDED_CALLS
        $script:OwnTimeout = $null
        try
        {
            # The kill switch would run Wait-Event inline, and it would then not time out.
            $env:RDA_BOUNDED_CALLS = $null
            try
            {
                Invoke-RdaBoundedCommand -CommandName 'Wait-Event' -Parameters @{ SourceIdentifier = 'rda-test-never-raised'; Timeout = 5 } -TimeoutSeconds 0.3
            }
            catch
            {
                $script:OwnTimeout = $_.Exception
            }
        }
        finally
        {
            $env:RDA_BOUNDED_CALLS = $SavedBoundedCalls
        }
        # Thread.Sleep, because Start-Sleep may be mocked here.
        $Deadline = [datetime]::UtcNow.AddSeconds(20)
        while ((Get-RdaStuckCallCount -Kind Runspace) -gt $StuckBefore -and [datetime]::UtcNow -lt $Deadline)
        {
            [System.Threading.Thread]::Sleep(100)
        }
        Get-RdaStuckCallCount -Kind Runspace | Should -Be $StuckBefore

        function New-UsageRow
        {
            param([string]$ResourceUri, $Quantity = 1)
            [pscustomobject]@{ Properties = [pscustomobject]@{
                    InstanceData = (@{ 'Microsoft.Resources' = @{ resourceUri = $ResourceUri; location = 'westeurope' } } | ConvertTo-Json -Compress)
                    MeterCategory = 'Networking'; MeterId = 'meter-1'; MeterName = 'Meter'; MeterRegion = 'EU West'; MeterSubCategory = ''
                    Quantity = $Quantity; Unit = '1 Hour'; UsageStartTime = [datetime]'2026-10-01'; UsageEndTime = [datetime]'2026-10-02'
                }
            }
        }

        # A usage page of $Count rows of resource group $Group: the last $LastDayRows
        # rows on $LastDay, the others on $FirstDay. $Token is its next-page marker.
        function New-DatedUsagePage
        {
            param([int]$Count, [datetime]$FirstDay, [datetime]$LastDay, [string]$Token = $null, [string]$Group = 'rg-one', [int]$LastDayRows = 1)
            $Rows = for ($i = 0; $i -lt $Count; $i++)
            {
                $Row = New-UsageRow -ResourceUri ('/subscriptions/sub-a/resourceGroups/{0}/providers/Microsoft.Network/networkSecurityGroups/nsg-{1}' -f $Group, $i)
                $Day = if ($i -ge $Count - $LastDayRows) { $LastDay } else { $FirstDay }
                $Row.Properties.UsageStartTime = $Day
                $Row.Properties.UsageEndTime = $Day.AddDays(1)
                $Row
            }
            [pscustomobject]@{ UsageAggregations = @($Rows); ContinuationToken = $(if ($Token) { $Token } else { $null }) }
        }

        # A usage row from its text: resource, meter, quantity, tag and usage day (2026-10-25 when none is given). With no resource its instance text names none.
        function New-SpecRow
        {
            param([string]$Spec)
            $Name, $Meter, $Quantity, $Tag, $Day = $Spec.Split(';')
            $Row = New-UsageRow -ResourceUri ('/subscriptions/sub-a/resourceGroups/rg-one/providers/Microsoft.Network/networkSecurityGroups/{0}' -f $Name) -Quantity ([decimal]$Quantity)
            $Row.Properties.MeterId = $Meter
            if (-not $Name) { $Row.Properties.InstanceData = '{"note":"' + $Tag + '"}' }
            elseif ($Tag) { $Row.Properties.InstanceData = $Row.Properties.InstanceData.Replace('"location"', '"tags":{"team":"' + $Tag + '"},"location"') }
            $Row.Properties.UsageStartTime = [datetime]$(if ($Day) { $Day } else { '2026-10-25' })
            $Row.Properties.UsageEndTime = $Row.Properties.UsageStartTime.AddDays(1)
            $Row
        }

        # Azure's answer for the one reported day it is asked for: the rows of $Page of that usage day (usage reported on its own day).
        function New-DayPage
        {
            param([object[]]$Page, [datetime]$Day)
            [pscustomobject]@{ UsageAggregations = @($Page | ForEach-Object { $_.UsageAggregations } | Where-Object { $_.Properties.UsageStartTime -eq $Day }); ContinuationToken = $null }
        }
    }

    BeforeEach {
        $script:SavedCulture = [System.Threading.Thread]::CurrentThread.CurrentCulture
        $script:SavedUICulture = [System.Threading.Thread]::CurrentThread.CurrentUICulture
        $script:SavedGlobals = @{}
        foreach ($Name in @('Subscriptions', 'ConsumptionFileCsv', 'ConsumptionRecordCount', 'ConsumptionFailedSubs'))
        {
            $script:SavedGlobals[$Name] = Get-Variable -Name $Name -Scope Global -ValueOnly -ErrorAction SilentlyContinue
        }
        $Global:Subscriptions = @([pscustomobject]@{ Id = 'sub-a'; Name = 'Alpha' })
        $Global:ConsumptionFileCsv = Join-Path $TestDrive ('consumption-{0}.csv' -f [guid]::NewGuid().ToString('N').Substring(0, 8))
        $Global:ConsumptionRecordCount = $null
        $Global:ConsumptionFailedSubs = $null
        $script:SubscriptionID = 'sub-a'
        $script:ResourceGroup = $null
        Mock Write-Log { }
        Mock Set-AzContext { [pscustomobject]@{ Subscription = [pscustomobject]@{ Id = $Subscription } } }
        Mock Get-AzContext { [pscustomobject]@{ Subscription = [pscustomobject]@{ Id = 'sub-a' } } }
        # No Marketplace usage: these cases are about the usage pages
        # (MarketplaceRead.Tests.ps1 covers the Marketplace read).
        Mock Get-MarketplaceConsumptionRows { , [System.Collections.Generic.List[object]]::new() }
        # No usage in the last reported day read on its own, but in the cases that are about it.
        $script:ReadLastDay = $false
        Mock Read-ConsumptionDay { [pscustomobject]@{ Settled = $true; Reason = ''; RowSum = New-ConsumptionRowSum; Days = 1 } } -ParameterFilter { $RetryOnce -and -not $script:ReadLastDay }
    }

    AfterEach {
        [System.Threading.Thread]::CurrentThread.CurrentCulture = $script:SavedCulture
        [System.Threading.Thread]::CurrentThread.CurrentUICulture = $script:SavedUICulture
        foreach ($Name in $script:SavedGlobals.Keys) { Set-Variable -Name $Name -Scope Global -Value $script:SavedGlobals[$Name] }
        Remove-Variable -Name SubscriptionID, ResourceGroup, ConsumptionWindow -Scope Script -ErrorAction SilentlyContinue
    }


    It 'writes a usage row without additionalInfo when the caller runs under Set-StrictMode -Version Latest' {
        $script:ConsumptionWindow = Get-ConsumptionWindow -Now ([datetime]'2026-10-27T10:00:00')
        Mock Get-UsageAggregates { [pscustomobject]@{ UsageAggregations = @(New-UsageRow -ResourceUri '/subscriptions/sub-a/resourceGroups/rg-one/providers/Microsoft.Network/networkSecurityGroups/nsg-1'); ContinuationToken = $null } }
        Set-StrictMode -Version Latest
        try { GetResorceConsumption }
        finally { Set-StrictMode -Off }
        @($Global:ConsumptionFailedSubs | Where-Object { $null -ne $_ }).Count | Should -Be 0
        $Rows = @(Import-Csv -Path $Global:ConsumptionFileCsv)
        $Rows.Count | Should -Be 1
        ($Rows[0].InstanceData | ConvertFrom-Json).'Microsoft.Resources'.additionalInfo.vCores | Should -Be 0
    }
    It 'collects the window the check queried at 23:59 when it runs after midnight' {
        $script:ConsumptionWindow = Get-ConsumptionWindow -Now ([datetime]'2026-10-27T23:59:00')
        Mock Get-Date { [datetime]'2026-10-28T00:01:00' }
        Mock Get-UsageAggregates { [pscustomobject]@{ UsageAggregations = @(New-UsageRow -ResourceUri '/subscriptions/sub-a/resourceGroups/rg-one/providers/Microsoft.Network/networkSecurityGroups/nsg-1'); ContinuationToken = $null } }
        GetResorceConsumption
        Should -Invoke Get-UsageAggregates -Times 1 -Exactly -ParameterFilter {
            $ReportedStartTime -eq [datetime]'2026-09-26' -and $ReportedEndTime -eq [datetime]'2026-10-26'
        }
        $Global:ConsumptionRecordCount | Should -Be 1
    }

    It 'keeps only the resource group''s rows by the check''s own test (Test-ConsumptionResourceUriInResourceGroup)' {
        $script:ConsumptionWindow = Get-ConsumptionWindow -Now ([datetime]'2026-10-27T10:00:00')
        $script:ResourceGroup = 'rg-one'
        Mock Get-UsageAggregates {
            $Rows = @(
                (New-UsageRow -ResourceUri '/subscriptions/sub-a/resourceGroups/RG-ONE/providers/Microsoft.Network/networkSecurityGroups/nsg-1')
                (New-UsageRow -ResourceUri '/subscriptions/sub-a/resourceGroups/rg-two/providers/Microsoft.Network/networkSecurityGroups/nsg-2')
            )
            [pscustomobject]@{ UsageAggregations = $Rows; ContinuationToken = $null }
        }
        GetResorceConsumption
        $Rows = @(Import-Csv -Path $Global:ConsumptionFileCsv)
        $Rows.Count | Should -Be 1
        $Rows[0].ResourceId | Should -Be '/subscriptions/sub-a/resourcegroups/rg-one/providers/microsoft.network/networksecuritygroups/nsg-1'
        $Uses = @($script:CollectionAst.FindAll({ param($N) $N -is [System.Management.Automation.Language.CommandAst] -and $N.GetCommandName() -eq 'Test-ConsumptionResourceUriInResourceGroup' }, $true))
        $Uses.Count | Should -Be 1
    }

    It 'under -ResourceGroup skips a usage row without a resource URI and keeps collecting the subscription' {
        $script:ConsumptionWindow = Get-ConsumptionWindow -Now ([datetime]'2026-10-27T10:00:00')
        $script:ResourceGroup = 'rg-one'
        Mock Get-UsageAggregates {
            $NoUri = New-UsageRow -ResourceUri 'placeholder'
            $NoUri.Properties.InstanceData = (@{ 'Microsoft.Resources' = @{ location = 'westeurope' } } | ConvertTo-Json -Compress)
            $Rows = @(
                $NoUri
                (New-UsageRow -ResourceUri '/subscriptions/sub-a/resourceGroups/rg-one/providers/Microsoft.Network/networkSecurityGroups/nsg-1')
            )
            [pscustomobject]@{ UsageAggregations = $Rows; ContinuationToken = $null }
        }
        GetResorceConsumption
        @(Import-Csv -Path $Global:ConsumptionFileCsv).Count | Should -Be 1
        @($Global:ConsumptionFailedSubs).Count | Should -Be 0
    }

    # A direct run over several subscriptions: the first one's second page
    # fails on every attempt, after its first page handed out a paging token.
    It 'starts the next subscription''s pull with no paging token after one failed part-way' {
        $script:ConsumptionWindow = Get-ConsumptionWindow -Now ([datetime]'2026-10-27T10:00:00')
        $script:SubscriptionID = $null
        $Global:Subscriptions = @([pscustomobject]@{ Id = 'sub-a'; Name = 'Alpha' }, [pscustomobject]@{ Id = 'sub-b'; Name = 'Beta' })
        $script:ContextSub = $null
        $script:UsageCalls = [System.Collections.Generic.List[string]]::new()
        Mock Set-AzContext { $script:ContextSub = $Subscription; [pscustomobject]@{ Subscription = [pscustomobject]@{ Id = $Subscription } } }
        Mock Get-AzContext { [pscustomobject]@{ Subscription = [pscustomobject]@{ Id = $script:ContextSub } } }
        Mock Start-Sleep { }
        Mock Get-UsageAggregates {
            $script:UsageCalls.Add(('{0} [{1}]' -f $script:ContextSub, $ContinuationToken))
            if ($script:ContextSub -eq 'sub-a' -and $ContinuationToken -eq 'token-a-page-2') { throw 'stand-in: the usage service returned an error for this page' }
            $Next = if ($script:ContextSub -eq 'sub-a') { 'token-a-page-2' } else { $null }
            [pscustomobject]@{ UsageAggregations = @(New-UsageRow -ResourceUri ('/subscriptions/{0}/resourceGroups/rg-one/providers/Microsoft.Network/networkSecurityGroups/nsg-1' -f $script:ContextSub)); ContinuationToken = $Next }
        }
        GetResorceConsumption
        @($script:UsageCalls | Where-Object { $_ -like 'sub-b *' }) | Should -Be @('sub-b []') -Because 'a token handed out for Alpha must not be sent with Beta''s first request'
        @($Global:ConsumptionFailedSubs).Id | Should -Be @('sub-a')
        $Global:ConsumptionRecordCount | Should -Be 2
    }

    It 'logs the other subscriptions of a -SubscriptionID run once, as a count in the debug log only' {
        $script:ConsumptionWindow = Get-ConsumptionWindow -Now ([datetime]'2026-10-27T10:00:00')
        $script:SubscriptionID = 'sub-b'
        $Global:Subscriptions = @(
            [pscustomobject]@{ Id = 'sub-a'; Name = 'Alpha' },
            [pscustomobject]@{ Id = 'sub-b'; Name = 'Beta' },
            [pscustomobject]@{ Id = 'sub-c'; Name = 'Gamma' })
        Mock Get-AzContext { [pscustomobject]@{ Subscription = [pscustomobject]@{ Id = 'sub-b' } } }
        Mock Get-UsageAggregates { [pscustomobject]@{ UsageAggregations = @(New-UsageRow -ResourceUri '/subscriptions/sub-b/resourceGroups/rg-one/providers/Microsoft.Network/networkSecurityGroups/nsg-1'); ContinuationToken = $null } }
        GetResorceConsumption
        Should -Invoke Write-Log -Times 0 -ParameterFilter { -not $NoConsole -and $Message -match 'Alpha|Gamma|Skipping' }
        Should -Invoke Write-Log -Times 1 -Exactly -ParameterFilter { $NoConsole -and $ToDebugLog -and $Message -match '\b2 other subscription\(s\)' -and $Message -notmatch 'Alpha|Gamma' }
        Should -Invoke Get-UsageAggregates -Times 1 -Exactly
        $Global:ConsumptionRecordCount | Should -Be 1
    }

    It 'counts the rows written to the consumption file, not the rows read' {
        $script:ConsumptionWindow = Get-ConsumptionWindow -Now ([datetime]'2026-10-27T10:00:00')
        $script:ResourceGroup = 'rg-one'
        Mock Get-UsageAggregates {
            $Rows = @(
                (New-UsageRow -ResourceUri '/subscriptions/sub-a/resourceGroups/rg-one/providers/Microsoft.Network/networkSecurityGroups/nsg-1')
                (New-UsageRow -ResourceUri '/subscriptions/sub-a/resourceGroups/rg-two/providers/Microsoft.Network/networkSecurityGroups/nsg-2')
                (New-UsageRow -ResourceUri '/subscriptions/sub-a/resourceGroups/rg-two/providers/Microsoft.Network/networkSecurityGroups/nsg-3')
            )
            [pscustomobject]@{ UsageAggregations = $Rows; ContinuationToken = $null }
        }
        GetResorceConsumption
        @(Import-Csv -Path $Global:ConsumptionFileCsv).Count | Should -Be 1
        $Global:ConsumptionRecordCount | Should -Be 1
    }

    It 'says how many rows were written when a later page fails' {
        $script:ConsumptionWindow = Get-ConsumptionWindow -Now ([datetime]'2026-10-27T10:00:00')
        Mock Start-Sleep { }
        Mock Get-UsageAggregates {
            if ($ContinuationToken -eq 'page-2') { throw (New-StatusException -Message 'stand-in: the usage request was refused' -Status Forbidden) }
            $Rows = @(
                (New-UsageRow -ResourceUri '/subscriptions/sub-a/resourceGroups/rg-one/providers/Microsoft.Network/networkSecurityGroups/nsg-1')
                (New-UsageRow -ResourceUri '/subscriptions/sub-a/resourceGroups/rg-one/providers/Microsoft.Network/networkSecurityGroups/nsg-2')
            )
            [pscustomobject]@{ UsageAggregations = $Rows; ContinuationToken = 'page-2' }
        }
        GetResorceConsumption
        @($Global:ConsumptionFailedSubs).Count | Should -Be 1
        $Global:ConsumptionFailedSubs[0].RecordsCollected | Should -Be 2
        $Global:ConsumptionFailedSubs[0].Message | Should -Match 'stopped at consumption page 2, after 2 record\(s\)'
        $Global:ConsumptionRecordCount | Should -Be 2
    }

    It 'does not retry a billing call that fails with <Status>, and records the subscription as incomplete' -ForEach @(
        @{ Status = 'Unauthorized'; Shape = 'cloud' }
        @{ Status = 'Forbidden'; Shape = 'cloud' }
        @{ Status = 'BadRequest'; Shape = 'http' }
        @{ Status = 'NotFound'; Shape = 'http' }
    ) {
        $script:ConsumptionWindow = Get-ConsumptionWindow -Now ([datetime]'2026-10-27T10:00:00')
        $script:FailStatus = $Status
        $script:FailShape = $Shape
        Mock Start-Sleep { }
        Mock Get-UsageAggregates {
            if ($script:FailShape -eq 'cloud') { throw (New-CloudShapedException -Message 'stand-in: the usage request failed' -Status $script:FailStatus) }
            throw (New-StatusException -Message 'stand-in: the usage request failed' -Status $script:FailStatus)
        }
        GetResorceConsumption
        Should -Invoke Get-UsageAggregates -Times 1 -Exactly
        Should -Invoke Start-Sleep -Times 0 -Exactly
        @($Global:ConsumptionFailedSubs).Count | Should -Be 1
        $Global:ConsumptionFailedSubs[0].Message | Should -Match 'stand-in: the usage request failed \(stopped at consumption page 1, after 0 record\(s\)'
    }

    It 'retries a billing call that fails with <Case>, waiting 2 then 4 seconds, and collects the subscription' -ForEach @(
        @{ Case = 'throttling (429)'; Status = 'TooManyRequests' }
        @{ Case = 'a server error (503)'; Status = 'ServiceUnavailable' }
        @{ Case = 'a transfer cut off part-way'; Status = 'Dropped' }
    ) {
        $script:ConsumptionWindow = Get-ConsumptionWindow -Now ([datetime]'2026-10-27T10:00:00')
        $script:FailStatus = $Status
        $script:Calls = 0
        Mock Start-Sleep { }
        Mock Get-UsageAggregates {
            $script:Calls++
            if ($script:Calls -le 2 -and $script:FailStatus -eq 'Dropped') { throw ([System.IO.IOException]::new('Error while copying content to a stream.')) }
            if ($script:Calls -le 2) { throw (New-CloudShapedException -Message 'stand-in: try again later' -Status $script:FailStatus) }
            [pscustomobject]@{ UsageAggregations = @(New-UsageRow -ResourceUri '/subscriptions/sub-a/resourceGroups/rg-one/providers/Microsoft.Network/networkSecurityGroups/nsg-1'); ContinuationToken = $null }
        }
        GetResorceConsumption
        Should -Invoke Get-UsageAggregates -Times 3 -Exactly
        Should -Invoke Start-Sleep -Times 1 -Exactly -ParameterFilter { $Seconds -eq 2 }
        Should -Invoke Start-Sleep -Times 1 -Exactly -ParameterFilter { $Seconds -eq 4 }
        @($Global:ConsumptionFailedSubs).Count | Should -Be 0
        $Global:ConsumptionRecordCount | Should -Be 1
    }

    It 'stops retrying a throttled billing call after 3 retries' {
        $script:ConsumptionWindow = Get-ConsumptionWindow -Now ([datetime]'2026-10-27T10:00:00')
        Mock Start-Sleep { }
        Mock Get-UsageAggregates { throw (New-StatusException -Message 'stand-in: too many requests' -Status TooManyRequests) }
        GetResorceConsumption
        Should -Invoke Get-UsageAggregates -Times 4 -Exactly
        @($Global:ConsumptionFailedSubs).Count | Should -Be 1
    }

    # An empty page is an answer object with no row. $null is no answer: it must not end the pull as if no page were left.
    It 'asks for the same page again when Azure gives back nothing at all: <Case>' -ForEach @(
        @{ Case = 'the first page, each time'; Answers = @('none', 'none', 'none', 'none'); Rows = 0; Page = 1 }
        @{ Case = 'the second page, each time'; Answers = @('page', 'none', 'none', 'none', 'none'); Rows = 1; Page = 2 }
        @{ Case = 'the first page, once'; Answers = @('none', 'page', 'last'); Rows = 2 }
        @{ Case = 'the second page, once'; Answers = @('page', 'none', 'last'); Rows = 2 }
    ) {
        $script:ConsumptionWindow = Get-ConsumptionWindow -Now ([datetime]'2026-10-27T10:00:00')
        $script:Answers = $Answers
        $script:Tokens = [System.Collections.Generic.List[string]]::new()
        Mock Start-Sleep { }
        Mock Get-UsageAggregates {
            $script:Tokens.Add([string]$ContinuationToken)
            $Answer = $script:Answers[$script:Tokens.Count - 1]
            if ($Answer -eq 'none') { return $null }
            [pscustomobject]@{ UsageAggregations = @(New-UsageRow -ResourceUri ('/subscriptions/sub-a/resourceGroups/rg-one/providers/Microsoft.Network/networkSecurityGroups/nsg-{0}' -f $Answer)); ContinuationToken = $(if ($Answer -eq 'page') { 'page-2' }) }
        }
        GetResorceConsumption
        $First = [array]::IndexOf($Answers, 'page')
        $script:Tokens | Should -Be @(for ($i = 0; $i -lt $Answers.Count; $i++) { if ($First -ge 0 -and $i -gt $First) { 'page-2' } else { '' } })
        Should -Invoke Start-Sleep -Times ([math]::Min(3, @($Answers | Where-Object { $_ -eq 'none' }).Count)) -Exactly
        $Global:ConsumptionRecordCount | Should -Be $Rows
        @($Global:ConsumptionFailedSubs | Where-Object { $null -ne $_ }).Count | Should -Be ([int]($null -ne $Page))
        if ($Page) { $Global:ConsumptionFailedSubs[0].Message | Should -BeExactly ('Azure gave back nothing (stopped at consumption page {0}, after {1} record(s); this subscription''s consumption is INCOMPLETE)' -f $Page, $Rows) }
    }

    It 'waits for the network and asks for the same page with the same token, writing it once and counting no attempt' {
        $script:ConsumptionWindow = Get-ConsumptionWindow -Now ([datetime]'2026-10-27T10:00:00')
        $Global:RdaNetworkDown = $false
        $script:Calls = 0
        $script:Tokens = [System.Collections.Generic.List[object]]::new()
        Mock Start-Sleep { }
        Mock Test-RdaAzureEndpoint { [pscustomobject]@{ Ok = $true; Status = 400; Failure = $null } }
        Mock Get-UsageAggregates {
            $script:Calls++
            $script:Tokens.Add($ContinuationToken)
            if ($script:Calls -eq 1) { return [pscustomobject]@{ UsageAggregations = @(New-UsageRow -ResourceUri '/subscriptions/sub-a/resourceGroups/rg-one/providers/Microsoft.Network/networkSecurityGroups/nsg-1'); ContinuationToken = 'page-2' } }
            if ($script:Calls -eq 2) { throw [System.Net.Http.HttpRequestException]::new('nodename nor servname provided, or not known (management.azure.com:443)', [System.Net.Sockets.SocketException]::new([int][System.Net.Sockets.SocketError]::HostNotFound)) }
            [pscustomobject]@{ UsageAggregations = @(New-UsageRow -ResourceUri '/subscriptions/sub-a/resourceGroups/rg-one/providers/Microsoft.Network/networkSecurityGroups/nsg-2'); ContinuationToken = $null }
        }
        GetResorceConsumption
        Should -Invoke Get-UsageAggregates -Times 3 -Exactly
        $script:Tokens[1] | Should -Be 'page-2'
        $script:Tokens[2] | Should -Be 'page-2'
        @(Import-Csv -LiteralPath $Global:ConsumptionFileCsv).Count | Should -Be 2
        @($Global:ConsumptionFailedSubs).Count | Should -Be 0
        # The network wait (15 s), not the retry backoff (2 s): no attempt was used.
        Should -Invoke Start-Sleep -Times 1 -Exactly -ParameterFilter { $Seconds -eq 15 }
        Should -Invoke Start-Sleep -Times 0 -Exactly -ParameterFilter { $Seconds -eq 2 }
    }

    It 'waits once for a page that ran out of its own time limit, then <Outcome>' -ForEach @(
        @{ Outcome = 'reads the same page once with the same token'; Timeouts = 1; Calls = 3; Rows = 2; Failed = 0 }
        @{ Outcome = 'uses its retries instead of waiting again'; Timeouts = 99; Calls = 6; Rows = 1; Failed = 1 }
    ) {
        # A frozen page (no exception, no answer) is what the time limit is for.
        Test-RdaBoundedTimeout -Exception $script:OwnTimeout | Should -BeTrue
        $script:Timeouts = $Timeouts
        $script:ConsumptionWindow = Get-ConsumptionWindow -Now ([datetime]'2026-10-27T10:00:00')
        $Global:RdaNetworkDown = $false
        $script:Calls = 0
        $script:Tokens = [System.Collections.Generic.List[object]]::new()
        Mock Start-Sleep { }
        Mock Test-RdaAzureEndpoint { [pscustomobject]@{ Ok = $true; Status = 400; Failure = $null } }
        Mock Get-UsageAggregates {
            $script:Calls++
            $script:Tokens.Add($ContinuationToken)
            if ($script:Calls -eq 1)
            {
                return [pscustomobject]@{ UsageAggregations = @(New-UsageRow -ResourceUri '/subscriptions/sub-a/resourceGroups/rg-one/providers/Microsoft.Network/networkSecurityGroups/nsg-1'); ContinuationToken = 'page-2' }
            }
            if ($script:Calls -le 1 + $script:Timeouts)
            {
                throw $script:OwnTimeout
            }
            [pscustomobject]@{ UsageAggregations = @(New-UsageRow -ResourceUri '/subscriptions/sub-a/resourceGroups/rg-one/providers/Microsoft.Network/networkSecurityGroups/nsg-2'); ContinuationToken = $null }
        }
        GetResorceConsumption
        Should -Invoke Get-UsageAggregates -Times $Calls -Exactly
        @($script:Tokens | Select-Object -Skip 1 | Where-Object { $_ -ne 'page-2' }).Count | Should -Be 0
        # One network wait only: a slow answer is not proof the network is down.
        Should -Invoke Test-RdaAzureEndpoint -Times 1 -Exactly
        @(Import-Csv -LiteralPath $Global:ConsumptionFileCsv).Count | Should -Be $Rows
        @($Global:ConsumptionFailedSubs).Count | Should -Be $Failed
    }

    It 'stops waiting for the network after 10 minutes, reports the subscription incomplete and does not wait again' {
        $script:ConsumptionWindow = Get-ConsumptionWindow -Now ([datetime]'2026-10-27T10:00:00')
        $Global:RdaNetworkDown = $false
        try
        {
            Mock Start-Sleep { }
            Mock Test-RdaAzureEndpoint { [pscustomobject]@{ Ok = $false; Status = $null; Failure = 'DNS failed' } }
            Mock Get-UsageAggregates { throw [System.Net.Http.HttpRequestException]::new('Name or service not known (management.azure.com:443)', [System.Net.Sockets.SocketException]::new([int][System.Net.Sockets.SocketError]::HostNotFound)) }
            GetResorceConsumption
            $Global:RdaNetworkDown | Should -BeTrue
            @($Global:ConsumptionFailedSubs).Count | Should -Be 1
            # One 10-minute wait (7 health checks), then no more tries of the page on the lost network.
            Should -Invoke Test-RdaAzureEndpoint -Times 7 -Exactly
            Should -Invoke Get-UsageAggregates -Times 1 -Exactly
        }
        finally
        {
            $Global:RdaNetworkDown = $false
        }
    }

    It 'retries a billing call that fails with an error it does not recognise (<Case>), and collects the subscription' -ForEach @(
        @{ Case = 'a request that could not be sent'; Shape = 'http' }
        @{ Case = 'a message only'; Shape = 'text' }
    ) {
        $script:ConsumptionWindow = Get-ConsumptionWindow -Now ([datetime]'2026-10-27T10:00:00')
        $script:FailShape = $Shape
        $script:Calls = 0
        Mock Start-Sleep { }
        Mock Get-UsageAggregates {
            $script:Calls++
            if ($script:Calls -eq 1 -and $script:FailShape -eq 'http') { throw ([System.Net.Http.HttpRequestException]::new('An error occurred while sending the request.')) }
            if ($script:Calls -eq 1) { throw 'stand-in: the usage service returned an error for this page' }
            [pscustomobject]@{ UsageAggregations = @(New-UsageRow -ResourceUri '/subscriptions/sub-a/resourceGroups/rg-one/providers/Microsoft.Network/networkSecurityGroups/nsg-1'); ContinuationToken = $null }
        }
        GetResorceConsumption
        Should -Invoke Get-UsageAggregates -Times 2 -Exactly
        Should -Invoke Start-Sleep -Times 1 -Exactly -ParameterFilter { $Seconds -eq 2 }
        @($Global:ConsumptionFailedSubs).Count | Should -Be 0
        $Global:ConsumptionRecordCount | Should -Be 1
    }

    It 'does not retry a billing call whose error has no status code and says <Case>' -ForEach @(
        @{ Case = 'access denied'; Message = 'Access denied.' }
        @{ Case = 'AuthorizationFailed'; Message = "AuthorizationFailed: The client does not have authorization to perform action 'Microsoft.Commerce/UsageAggregates/read'." }
        @{ Case = 'Forbidden'; Message = "Operation returned an invalid status code 'Forbidden'" }
        @{ Case = 'Unauthorized'; Message = 'Unauthorized' }
        @{ Case = 'BadRequest'; Message = 'BadRequest: the request is not valid.' }
        @{ Case = '404 (Not Found)'; Message = 'Response status code does not indicate success: 404 (Not Found).' }
    ) {
        $script:ConsumptionWindow = Get-ConsumptionWindow -Now ([datetime]'2026-10-27T10:00:00')
        $script:FailMessage = $Message
        Mock Start-Sleep { }
        Mock Get-UsageAggregates { throw ([System.Net.Http.HttpRequestException]::new($script:FailMessage)) }
        GetResorceConsumption
        Should -Invoke Get-UsageAggregates -Times 1 -Exactly
        Should -Invoke Start-Sleep -Times 0 -Exactly
        @($Global:ConsumptionFailedSubs).Count | Should -Be 1
    }

    It 'stops a subscription''s pull at the page limit and reports it incomplete, naming the limit' {
        $script:ConsumptionWindow = Get-ConsumptionWindow -Now ([datetime]'2026-10-27T10:00:00')
        $script:Calls = 0
        Mock Get-UsageAggregates {
            $script:Calls++
            # Ends a loop with no limit, so the test fails instead of running on.
            if ($script:Calls -gt 50) { throw 'stand-in: the pages did not stop' }
            [pscustomobject]@{ UsageAggregations = @(New-UsageRow -ResourceUri ('/subscriptions/sub-a/resourceGroups/rg-one/providers/Microsoft.Network/networkSecurityGroups/nsg-{0}' -f $script:Calls)); ContinuationToken = ('page-{0}' -f ($script:Calls + 1)) }
        }
        GetResorceConsumption -MaxPages 3
        Should -Invoke Get-UsageAggregates -Times 3 -Exactly
        @(Import-Csv -Path $Global:ConsumptionFileCsv).Count | Should -Be 3
        @($Global:ConsumptionFailedSubs).Count | Should -Be 1
        $Global:ConsumptionFailedSubs[0].Message | Should -Match 'the limit of 3 usage pages for one subscription'
        $Global:ConsumptionFailedSubs[0].Message | Should -Match 'stopped at consumption page 4, after 3 record\(s\); this subscription''s consumption is INCOMPLETE'
        $Global:ConsumptionFailedSubs[0].Complete | Should -BeFalse
        $Global:ConsumptionFailedSubs[0].PageAtFailure | Should -Be 4
        $Global:ConsumptionFailedSubs[0].RecordsCollected | Should -Be 3
    }

    It 'says once in the log that the first and the last day can hold part of a day (<Case>)' -ForEach @(
        @{ Case = 'a direct run, on the screen too'; Wrapped = $false; Culture = 'en-US' }
        @{ Case = 'a run for Run-AllSubscriptions.ps1, in its debug log only'; Wrapped = $true; Culture = 'en-US' }
        @{ Case = 'a host with another calendar'; Wrapped = $false; Culture = 'th-TH' }
    ) {
        $script:Wrapped = $Wrapped
        Mock Get-UsageAggregates { [pscustomobject]@{ UsageAggregations = @(); ContinuationToken = $null } }
        $SavedRunAllSubs = Get-Variable -Name RunAllSubs -Scope Script -ValueOnly -ErrorAction SilentlyContinue
        $script:ConsumptionWindow = Get-ConsumptionWindow -Now ([datetime]'2026-10-27T10:00:00')
        [System.Threading.Thread]::CurrentThread.CurrentCulture = $Culture
        try
        {
            $script:RunAllSubs = [switch]$Wrapped
            GetResorceConsumption
        }
        finally { $script:RunAllSubs = $SavedRunAllSubs }
        $script:Text = 'The usage is read by the time Azure recorded it, so the first day (2026-09-26) and the last day (2026-10-25) in the file can hold only part of that day.'
        Should -Invoke Write-Log -Times 1 -Exactly -ParameterFilter { $Severity -eq 'Info' -and $Message -ceq $script:Text }
        Should -Invoke Write-Log -Times 1 -Exactly -ParameterFilter { $Message -ceq $script:Text -and [bool]$NoConsole -eq $script:Wrapped -and [bool]$ToDebugLog -eq $script:Wrapped }
    }

    # The pull holds 5 rows of 2026-10-01 and 5 of 2026-10-25, the last day of the window. $First and $Second: the answers when the last day is read on
    # its own, before and after the pull: how many rows, -1 for a refusal, '5+' for 5 rows and a next-page marker, '5!' for 5 rows and one with no quantity,
    # 'none' for nothing at all, no answer object. $Short: how many rows the run names as missing. $Unsure: the second read brought no clear answer.
    It 'reads the last reported day on its own before the pull: <Case>' -ForEach @(
        @{ Case = 'every row is in the pull'; First = @(5); Second = @(); Short = 0; Line = '' }
        @{ Case = 'the day holds nothing'; First = @(0); Second = @(); Short = 0; Line = '' }
        @{ Case = 'two rows are not in the pull, and Azure has them still'; First = @(7); Second = @(7); Short = 2; Line = '' }
        @{ Case = 'one of two rows that are not in the pull is there still'; First = @(7); Second = @(6); Short = 1; Line = '' }
        @{ Case = 'two rows are not in the pull, and Azure does not have them the second time'; First = @(7); Second = @(5); Short = 0; Line = '' }
        # Azure sends the rows by usage day, so rows of other days can stand after the last day's: this read cannot see that those are missing.
        @{ Case = 'only rows of another day are not in the pull, which it does not see'; First = @(5); Second = @(); Short = 0; Line = ''; Left = 3 }
        @{ Case = 'the subscription has no usage'; First = @(0); Second = @(); Short = 0; Line = ''; Empty = $true }
        @{ Case = 'the day is refused two times'; First = @(-1, -1); Second = @(); Short = 0; Waits = 1; Line = 'no answer for 2026-10-25' }
        @{ Case = 'the day is refused once'; First = @(-1, 5); Second = @(); Short = 0; Waits = 1; Line = '' }
        @{ Case = 'the day is refused once, and two rows are not in the pull'; First = @(-1, 7); Second = @(7); Short = 2; Waits = 1; Line = '' }
        @{ Case = 'two rows are not in the pull, and the day is refused the second time'; First = @(7); Second = @(-1, -1, -1, -1); Short = 2; Unsure = $true; Waits = 3; Line = 'no answer for 2026-10-25 (stand-in: not now (429 Too Many Requests))' }
        @{ Case = 'two rows are not in the pull, and the day comes on a second try, with them'; First = @(7); Second = @(-1, 7); Short = 2; Waits = 1; Line = '' }
        @{ Case = 'two rows are not in the pull, and the day comes on a second try, without them'; First = @(7); Second = @(-1, 5); Short = 0; Waits = 1; Line = '' }
        @{ Case = 'two rows are not in the pull, and the second page of the day is refused'; First = @(7); Second = @('5+', -1, -1, -1, -1); Short = 2; Unsure = $true; Waits = 3; Line = 'no answer for 2026-10-25 (stand-in: not now (429 Too Many Requests))' }
        @{ Case = 'two rows are not in the pull, and the day has one of them when its next-page marker comes twice'; First = @(7); Second = @('6+', '6+'); Short = 2; Unsure = $true; Line = 'Azure sent a next-page marker of 2026-10-25 a second time' }
        @{ Case = 'two rows are not in the pull, and the day has more pages than the limit'; First = @(7); Second = @('5+'); Short = 2; Unsure = $true; Line = 'the days have more than 1 pages'; MaxPages = 1 }
        @{ Case = 'two rows are not in the pull, and a row of the day cannot be read the second time'; First = @(7); Second = @('5!'); Short = 2; Unsure = $true; Line = 'a usage row has no quantity or no usage time' }
        @{ Case = 'two rows are not in the pull, and Azure gives back nothing the second time'; First = @(7); Second = @('none', 'none', 'none', 'none'); Short = 2; Unsure = $true; Waits = 3; Line = 'no answer for 2026-10-25 (Azure gave back nothing)' }
        @{ Case = 'two rows are not in the pull, and the day has no row the second time'; First = @(7); Second = @(0); Short = 2; Unsure = $true; Line = 'it had usage before the pull and has none after it' }
        @{ Case = 'two rows are not in the pull, and the day lacks two rows of the pull as well the second time'; First = @(7); Second = @(3); Short = 2; Unsure = $true; Line = 'it lacks usage that the pull has' }
        @{ Case = 'Azure gives back nothing for the day'; First = @('none', 'none'); Second = @(); Short = 0; Waits = 1; Line = 'no answer for 2026-10-25' }
        @{ Case = 'two rows of a first read in part are not in the pull, and Azure has them still'; First = @('7+', -1, -1); Second = @(7); Short = 2; Waits = 1; Line = 'no answer for 2026-10-25' }
    ) {
        $script:ReadLastDay = $true
        $script:ConsumptionWindow = Get-ConsumptionWindow -Now ([datetime]'2026-10-27T10:00:00')
        $script:Pull = New-DatedUsagePage -Count 10 -FirstDay ([datetime]'2026-10-01') -LastDay ([datetime]'2026-10-25') -LastDayRows 5
        if ($Empty) { $script:Pull.UsageAggregations = @() }
        if ($Left) { $script:Pull.UsageAggregations = @($script:Pull.UsageAggregations | Select-Object -Skip $Left) }
        # The rows of the last day, and more of the same day that the pull does not hold.
        $script:LastRows = @($script:Pull.UsageAggregations | Select-Object -Last 5) + @((New-DatedUsagePage -Count 5 -FirstDay ([datetime]'2026-10-25') -LastDay ([datetime]'2026-10-25') -Group 'rg-more').UsageAggregations)
        $script:DayRows = @($First) + @($Second)
        $Reads = $script:DayRows.Count
        $script:Order = [System.Collections.Generic.List[string]]::new()
        Mock Start-Sleep { }
        Mock Get-UsageAggregates {
            if ($ReportedStartTime -eq $script:ConsumptionWindow.Start) { $script:Order.Add('pull'); return $script:Pull }
            $Answer = [string]$script:DayRows[@($script:Order | Where-Object { $_ -ceq 'day' }).Count]
            $script:Order.Add('day')
            if (-not $Answer -or $Answer -eq '-1') { throw 'stand-in: not now (429 Too Many Requests)' }
            if ($Answer -eq 'none') { return $null }
            $Rows = @($script:LastRows | Select-Object -First ([int]$Answer.TrimEnd('+', '!')))
            if ($Answer.EndsWith('!')) { $Rows += [pscustomobject]@{ Properties = [pscustomobject]@{ MeterId = 'meter-1'; Quantity = $null; InstanceData = '{}'; UsageStartTime = [datetime]'2026-10-25'; UsageEndTime = [datetime]'2026-10-26' } } }
            [pscustomobject]@{ UsageAggregations = $Rows; ContinuationToken = $(if ($Answer.EndsWith('+')) { 'day-2' }) }
        }
        if ($MaxPages) { GetResorceConsumption -MaxPages $MaxPages } else { GetResorceConsumption }
        $script:Order | Should -Be (@('day') * $First.Count + 'pull' + @('day') * $Second.Count)
        Should -Invoke Get-UsageAggregates -Times $Reads -Exactly -ParameterFilter { $ReportedStartTime -eq [datetime]'2026-10-25' -and $ReportedStartTime.Kind -eq 'Unspecified' -and $ReportedEndTime -eq $script:ConsumptionWindow.End -and $ShowDetails -and $AggregationGranularity -eq 'Daily' }
        Should -Invoke Start-Sleep -Times ([int]$Waits) -Exactly
        $Global:ConsumptionRecordCount | Should -Be $(if ($Empty) { 0 } else { 10 - $Left })
        @($Global:ConsumptionFailedSubs | Where-Object { $null -ne $_ }).Count | Should -Be ([int]($Short -gt 0))
        if ($Short -gt 0)
        {
            $Entry = $Global:ConsumptionFailedSubs[0]
            $Start = 'Azure ended the usage pages early: the newest usage is missing, {0} usage row(s) for {0} resource and meter pair(s), reported on 2026-10-25, the last day of the window{1} (stopped at consumption page 1, after 10 record(s); this subscription''s consumption is INCOMPLETE) Run the same command again to read it again;' -f $Short, $(if ($Unsure) { '; Azure did not confirm it, as it gave no clear answer when asked for that day again' })
            $Entry.Message.StartsWith($Start, [System.StringComparison]::Ordinal) | Should -BeTrue -Because $Entry.Message
            $Entry.Complete | Should -BeFalse
            # The reason the retry list keeps, up to its limit (RetryLimit.Tests.ps1).
            . (Join-Path $script:RepoRoot 'Functions/RunAllSubscriptions.Functions.ps1')
            (Get-IncompleteDataReason -ConsumptionEntries @($Entry)).StartsWith('Consumption incomplete: ' + $Start, [System.StringComparison]::Ordinal) | Should -BeTrue
        }
        $script:Said = 'Consumption for Alpha: the last reported day was not read whole for its check: {0}.' -f $Line
        Should -Invoke Write-Log -Times ([int]($Line -ne '')) -Exactly -ParameterFilter { $NoConsole -and $ToDebugLog -and $Severity -eq 'Info' -and $Message -ceq $script:Said }
        Should -Invoke Write-Log -Times ([int]($Line -ne '')) -Exactly -ParameterFilter { $Message -match 'last reported day' }
        # In the log a run always has, when the first read is not whole. A second read that is not whole is named with the missing rows.
        $script:Told = 'Consumption for Alpha: the newest usage was not checked: Azure gave no whole answer when asked for 2026-10-25, the last day of the window, alone. The usage pages are read as always.'
        $script:Words = 'error|warn|fail|exception|terminat|denied|cannot|could not|unable|skipp|incomplete|abort|retry|not found'
        $NotRead = [int]([string]$First[-1] -in '-1', 'none')
        Should -Invoke Write-Log -Times $NotRead -Exactly -ParameterFilter { $Severity -eq 'Info' -and -not $NoConsole -and -not $ToDebugLog -and $Message -ceq $script:Told -and $Message -notmatch $script:Words }
        Should -Invoke Write-Log -Times $NotRead -Exactly -ParameterFilter { $Message -match 'newest usage was not checked' }
        # The retry line of a usage page, which says how often the day can be asked for again.
        $Again = @($First | Where-Object { [string]$_ -in '-1', 'none' }).Count - $NotRead
        Should -Invoke Write-Log -Times $Again -Exactly -ParameterFilter { $Severity -eq 'Warning' -and $Message -match '^Consumption page query failed for Alpha \(attempt 1/1\): .*\. Retrying in 2s\.\.\.$' }
    }

    It 'names only the HTTP status when the last reported day is refused, asks no second time and takes the pull: <Status>' -ForEach @(@{ Status = 400 }, @{ Status = 403 }) {
        $script:ReadLastDay = $true
        $script:Refused = $Status
        $script:ConsumptionWindow = Get-ConsumptionWindow -Now ([datetime]'2026-10-27T10:00:00')
        Mock Start-Sleep { }
        Mock Get-UsageAggregates {
            if ($ReportedStartTime -ne $script:ConsumptionWindow.Start) { throw (New-ConsumptionHttpException -Message 'stand-in: an error, access denied' -Status $script:Refused) }
            New-DatedUsagePage -Count 2 -FirstDay ([datetime]'2026-10-24') -LastDay ([datetime]'2026-10-25')
        }
        GetResorceConsumption
        Should -Invoke Get-UsageAggregates -Times 1 -Exactly -ParameterFilter { $ReportedStartTime -eq [datetime]'2026-10-25' }
        Should -Invoke Start-Sleep -Times 0 -Exactly
        @($Global:ConsumptionFailedSubs | Where-Object { $null -ne $_ }).Count | Should -Be 0
        $Global:ConsumptionRecordCount | Should -Be 2
        $script:Said = 'Consumption for Alpha: the last reported day was not read whole for its check: no answer for 2026-10-25 (HTTP {0}).' -f $Status
        Should -Invoke Write-Log -Times 1 -Exactly -ParameterFilter { $ToDebugLog -and $Message -ceq $script:Said }
    }

    It 'waits for the network once for the last reported day, then <Case>' -ForEach @(
        @{ Case = 'reads it'; Lost = 1; Checked = 1 }
        @{ Case = 'goes on without it'; Lost = 2; Checked = 0 }
    ) {
        $script:ReadLastDay = $true
        $script:Lost = $Lost
        $script:DayAsked = 0
        $script:ConsumptionWindow = Get-ConsumptionWindow -Now ([datetime]'2026-10-27T10:00:00')
        $Global:RdaNetworkDown = $false
        Mock Start-Sleep { }
        Mock Test-RdaAzureEndpoint { [pscustomobject]@{ Ok = $true; Status = 401; Failure = '' } }
        Mock Get-UsageAggregates {
            if ($ReportedStartTime -ne $script:ConsumptionWindow.Start)
            {
                $script:DayAsked++
                if ($script:DayAsked -le $script:Lost) { throw [System.Net.Http.HttpRequestException]::new('stand-in', [System.Net.Sockets.SocketException]::new([int][System.Net.Sockets.SocketError]::HostNotFound)) }
            }
            New-DatedUsagePage -Count 1 -FirstDay ([datetime]'2026-10-25') -LastDay ([datetime]'2026-10-25')
        }
        GetResorceConsumption
        $script:DayAsked | Should -Be 2
        Should -Invoke Test-RdaAzureEndpoint -Times 1 -Exactly
        # The wait names it as a usage page.
        Should -Invoke Write-Log -Times 1 -Exactly -ParameterFilter { $Message -like '`[network`] Azure could not be reached during consumption page 1 of Alpha, reported on 2026-10-25; pausing *' }
        Should -Invoke Write-Log -Times (1 - $Checked) -Exactly -ParameterFilter { $Message -match 'newest usage was not checked' }
        @($Global:ConsumptionFailedSubs | Where-Object { $null -ne $_ }).Count | Should -Be 0
        $Global:ConsumptionRecordCount | Should -Be 1
    }

    It 'leaves no error line in a running transcript when the last reported day gets no answer' {
        $script:ReadLastDay = $true
        # The error as the time-limited call hands it over: the stand-in throws only where it is not asked for that.
        Mock Invoke-RdaBoundedCommand { if ($null -eq $Failed) { throw 'stand-in: not now' }; $Failed['Error'] = [System.Management.Automation.ErrorRecord]::new([System.Exception]::new('stand-in: not now'), 'stand-in', 'CloseError', $null) }
        Mock Start-Sleep { }
        $Transcript = Join-Path $TestDrive ('transcript-{0}.txt' -f [guid]::NewGuid().ToString('N'))
        $null = Start-Transcript -LiteralPath $Transcript -UseMinimalHeader
        try { $Read = Read-ConsumptionDay -Subscription $Global:Subscriptions[0] -Start ([datetime]'2026-10-25') -End ([datetime]'2026-10-26') -RetryOnce:$true }
        finally { $null = Stop-Transcript }
        $Read.Settled | Should -BeFalse
        Should -Invoke Invoke-RdaBoundedCommand -Times 2 -Exactly
        [System.IO.File]::ReadAllText($Transcript) | Should -Not -Match 'TerminatingError'
    }

    # Each row: resource, meter, quantity, tag and usage day (2026-10-25 when none is given). $Day: the rows the last day has before the pull, and $Pull those the pull has,
    # each on top of 2 rows that are in both; $Again: the rows the day has after the pull, on top of the same 2, when they are not those of $Day.
    # $Short: how many rows the run names as missing.
    It 'counts a row of the last reported day as missing only when it is usage, and the pull has none of its resource, meter and usage day: <Case>' -ForEach @(
        @{ Case = 'a row of zero that the pull leaves out'; Day = @('nsg-x;meter-1;0'); Pull = @(); Reads = 1; Short = 0 }
        @{ Case = 'usage and its refund'; Day = @('nsg-x;meter-1;5', 'nsg-x;meter-1;-5'); Pull = @(); Reads = 1; Short = 0 }
        @{ Case = 'a tag added that day'; Day = @('nsg-x;meter-1;1;new'); Pull = @('nsg-x;meter-1;1'); Reads = 1; Short = 0 }
        @{ Case = 'usage before and after a new tag, in one row of the pull'; Day = @('nsg-x;meter-1;1', 'nsg-x;meter-1;2;new'); Pull = @('nsg-x;meter-1;3;new'); Reads = 1; Short = 0 }
        @{ Case = 'a resource id in other letter case'; Day = @('NSG-X;meter-1;1'); Pull = @('nsg-x;meter-1;1'); Reads = 1; Short = 0 }
        @{ Case = 'a missing row beside a row of zero'; Day = @('nsg-x;meter-1;1', 'nsg-y;meter-1;0'); Pull = @(); Reads = 2; Short = 1 }
        @{ Case = 'a missing refund'; Day = @('nsg-x;meter-1;-5'); Pull = @(); Reads = 2; Short = 1 }
        @{ Case = 'the pull has another meter of the resource'; Day = @('nsg-x;meter-2;1'); Pull = @('nsg-x;meter-1;1'); Reads = 2; Short = 1 }
        @{ Case = 'the pull has another usage day of the resource'; Day = @('nsg-x;meter-1;1'); Pull = @('nsg-x;meter-1;1;;2026-10-24'); Reads = 2; Short = 1 }
        @{ Case = 'the pull has another resource with the meter'; Day = @('nsg-x;meter-1;1'); Pull = @('nsg-z;meter-1;1'); Reads = 2; Short = 1 }
        @{ Case = 'rows that name no resource, with other text'; Day = @(';meter-1;1;one'); Pull = @(';meter-1;1;other'); Reads = 2; Short = 1 }
        @{ Case = 'a missing row that has a new tag the second time'; Day = @('nsg-x;meter-1;1'); Pull = @(); Again = @('nsg-x;meter-1;1;new'); Reads = 2; Short = 1 }
        @{ Case = 'a missing row that is zero the second time'; Day = @('nsg-x;meter-1;1'); Pull = @(); Again = @('nsg-x;meter-1;0'); Reads = 2; Short = 0 }
        # The second read is whole only when it has the rows of the first that the pull has. A row taken back before the pull is in neither: it is gone. One taken back after
        # the pull makes the second read one that lacks rows of the pull, so a row that is missing stays missing. A late row is in what is read after it, and counts nowhere.
        @{ Case = 'the second read lacks the missing row and a row the pull has'; Day = @('nsg-x;meter-1;1', 'nsg-y;meter-1;1'); Pull = @('nsg-y;meter-1;1'); Again = @(); Reads = 2; Short = 1; Unsure = $true }
        @{ Case = 'a row the pull has is taken back after it, while another is missing'; Day = @('nsg-x;meter-1;1', 'nsg-y;meter-1;1'); Pull = @('nsg-y;meter-1;1'); Again = @('nsg-x;meter-1;1'); Reads = 2; Short = 1; Unsure = $true }
        @{ Case = 'a row the pull has is zero the second time, while another is missing'; Day = @('nsg-x;meter-1;1', 'nsg-y;meter-1;1'); Pull = @('nsg-y;meter-1;1'); Again = @('nsg-y;meter-1;0'); Reads = 2; Short = 1; Unsure = $true }
        @{ Case = 'a row is taken back before the pull'; Day = @('nsg-x;meter-1;1'); Pull = @(); Again = @(); Reads = 2; Short = 0 }
        @{ Case = 'a row is taken back before the pull, and one of zero is not there again'; Day = @('nsg-x;meter-1;1', 'nsg-y;meter-1;0'); Pull = @('nsg-y;meter-1;0'); Again = @(); Reads = 2; Short = 0 }
        @{ Case = 'a row the pull has has a new tag the second time, while another is missing'; Day = @('nsg-x;meter-1;1', 'nsg-y;meter-1;1'); Pull = @('nsg-y;meter-1;1'); Again = @('nsg-x;meter-1;1', 'nsg-y;meter-1;1;new'); Reads = 2; Short = 1 }
        @{ Case = 'a late row is in the pull, in neither read of the day'; Day = @('nsg-x;meter-1;1'); Pull = @('nsg-l;meter-1;1'); Reads = 2; Short = 1 }
        @{ Case = 'a late row is in the second read only'; Day = @('nsg-x;meter-1;1'); Pull = @(); Again = @('nsg-x;meter-1;1', 'nsg-l;meter-1;1'); Reads = 2; Short = 1 }
    ) {
        $script:ReadLastDay = $true
        $script:ConsumptionWindow = Get-ConsumptionWindow -Now ([datetime]'2026-10-27T10:00:00')
        $Both = @('nsg-1;meter-1;1', 'nsg-2;meter-1;1')
        $Later = if ($null -ne $Again) { $Again } else { $Day }
        $script:Answers = @(foreach ($Specs in ($Both + $Day), ($Both + $Pull), ($Both + @($Later | Where-Object { $_ })))
            {
                [pscustomobject]@{ ContinuationToken = $null; UsageAggregations = @(foreach ($Spec in $Specs) { New-SpecRow $Spec }) }
            })
        $script:Asked = 0
        Mock Start-Sleep { }
        Mock Get-UsageAggregates { $script:Asked++; $script:Answers[$script:Asked - 1] }
        GetResorceConsumption
        $script:Asked | Should -Be ($Reads + 1)
        $Entries = @($Global:ConsumptionFailedSubs | Where-Object { $null -ne $_ })
        $Entries.Count | Should -Be ([int]($Short -gt 0))
        $Global:ConsumptionRecordCount | Should -Be (2 + $Pull.Count)
        if ($Short -gt 0)
        {
            $Entries[0].Message | Should -BeLike ('Azure ended the usage pages early: the newest usage is missing, {0} usage row(s) for {0} resource and meter pair(s), reported on 2026-10-25, the last day of the window{1} (stopped at*' -f $Short, $(if ($Unsure) { '; Azure did not confirm it, as it gave no clear answer when asked for that day again' }))
        }
        $script:Said = 'Consumption for Alpha: the last reported day was not read whole for its check: it lacks usage that the pull has.'
        Should -Invoke Write-Log -Times ([int][bool]$Unsure) -Exactly -ParameterFilter { $NoConsole -and $ToDebugLog -and $Message -ceq $script:Said }
        Should -Invoke Write-Log -Times ([int][bool]$Unsure) -Exactly -ParameterFilter { $Message -match 'last reported day' }
    }

    It 'takes a row of the last reported day as read when the pull has more usage in it, or it is of another resource group' {
        $script:ReadLastDay = $true
        $script:ResourceGroup = 'rg-one'
        $script:ConsumptionWindow = Get-ConsumptionWindow -Now ([datetime]'2026-10-27T10:00:00')
        $Own = New-DatedUsagePage -Count 2 -FirstDay ([datetime]'2026-10-24') -LastDay ([datetime]'2026-10-24')
        $script:Pull = New-DatedUsagePage -Count 3 -FirstDay ([datetime]'2026-10-24') -LastDay ([datetime]'2026-10-25') -Group 'rg-two'
        $script:Pull.UsageAggregations = @($Own.UsageAggregations) + @($script:Pull.UsageAggregations)
        # A part of each row's usage was reported on the day before.
        $script:Part = [pscustomobject]@{ UsageAggregations = @($script:Pull.UsageAggregations | ForEach-Object { $Row = $_.Properties.PSObject.Copy(); $Row.Quantity = 0.25; [pscustomobject]@{ Properties = $Row } }); ContinuationToken = $null }
        Mock Get-UsageAggregates { if ($ReportedStartTime -eq $script:ConsumptionWindow.Start) { $script:Pull } else { $script:Part } }
        GetResorceConsumption
        @($Global:ConsumptionFailedSubs | Where-Object { $null -ne $_ }).Count | Should -Be 0
        $Global:ConsumptionRecordCount | Should -Be 2
        Should -Invoke Get-UsageAggregates -Times 2 -Exactly
    }

    It 'holds each subscription against its own last reported day, and reads it once when the pull stops' {
        $script:ReadLastDay = $true
        $script:SubscriptionID = $null
        $Global:Subscriptions = @([pscustomobject]@{ Id = 'sub-a'; Name = 'Alpha' }, [pscustomobject]@{ Id = 'sub-b'; Name = 'Beta' })
        $script:Context = ''
        Mock Set-AzContext { $script:Context = [string]$Subscription; [pscustomobject]@{ Subscription = [pscustomobject]@{ Id = $Subscription } } }
        Mock Get-AzContext { [pscustomobject]@{ Subscription = [pscustomobject]@{ Id = $script:Context } } }
        $script:ConsumptionWindow = Get-ConsumptionWindow -Now ([datetime]'2026-10-27T10:00:00')
        $script:Day = New-DatedUsagePage -Count 2 -FirstDay ([datetime]'2026-10-25') -LastDay ([datetime]'2026-10-25')
        $script:Bill = New-DatedUsagePage -Count 3 -FirstDay ([datetime]'2026-10-01') -LastDay ([datetime]'2026-10-01')
        Mock Start-Sleep { }
        Mock Get-UsageAggregates {
            if ($ReportedStartTime -ne $script:ConsumptionWindow.Start) { if ($script:Context -eq 'sub-a') { return $script:Day } else { return [pscustomobject]@{ UsageAggregations = @(); ContinuationToken = $null } } }
            if ($script:Context -eq 'sub-a') { throw 'stand-in: refused (403 Forbidden)' }
            $script:Bill
        }
        GetResorceConsumption
        @($Global:ConsumptionFailedSubs).Count | Should -Be 1
        $Global:ConsumptionFailedSubs[0].Name | Should -Be 'Alpha'
        $Global:ConsumptionFailedSubs[0].Message | Should -BeLike 'stand-in: refused*'
        Should -Invoke Get-UsageAggregates -Times 2 -Exactly -ParameterFilter { $ReportedStartTime -eq [datetime]'2026-10-25' }
    }

    It 'collects a subscription whose last page is the page limit' {
        $script:ConsumptionWindow = Get-ConsumptionWindow -Now ([datetime]'2026-10-27T10:00:00')
        $script:Calls = 0
        Mock Get-UsageAggregates {
            $script:Calls++
            $Next = if ($script:Calls -lt 3) { 'page-{0}' -f ($script:Calls + 1) } else { $null }
            [pscustomobject]@{ UsageAggregations = @(New-UsageRow -ResourceUri '/subscriptions/sub-a/resourceGroups/rg-one/providers/Microsoft.Network/networkSecurityGroups/nsg-1'); ContinuationToken = $Next }
        }
        GetResorceConsumption -MaxPages 3
        @($Global:ConsumptionFailedSubs).Count | Should -Be 0
        $Global:ConsumptionRecordCount | Should -Be 3
    }

    # A stand-in for Azure sending a next-page marker again: $Markers holds the marker of each answer.
    It 'stops at the first next-page marker Azure sends again, writes no page twice and reports the subscription incomplete (<Case>)' -ForEach @(
        @{ Case = 'the marker of the page before'; Markers = @('page-2', 'page-2'); Page = 2 }
        @{ Case = 'a marker sent earlier in the pull'; Markers = @('page-2', 'page-3', 'page-4', 'page-2'); Page = 4 }
    ) {
        $script:ConsumptionWindow = Get-ConsumptionWindow -Now ([datetime]'2026-10-27T10:00:00')
        $script:Markers = $Markers
        $script:Calls = 0
        Mock Get-UsageAggregates {
            $script:Calls++
            # Ends a loop with no guard, so the test fails instead of running on.
            if ($script:Calls -gt 50) { throw 'stand-in: the pages did not stop (403 Forbidden)' }
            # A reported day read on its own: usage the pull does not have.
            if (($ReportedEndTime - $ReportedStartTime).Days -eq 1) { $script:Calls--; return New-DatedUsagePage -Count 1 -FirstDay $ReportedStartTime -LastDay $ReportedStartTime -Group 'rg-more' }
            # The answer that brings a marker again is the page that brought it first.
            $Number = [array]::IndexOf($script:Markers, $script:Markers[[math]::Min($script:Calls, $script:Markers.Count) - 1]) + 1
            [pscustomobject]@{ UsageAggregations = @(New-UsageRow -ResourceUri ('/subscriptions/sub-a/resourceGroups/rg-one/providers/Microsoft.Network/networkSecurityGroups/nsg-{0}' -f $Number)); ContinuationToken = $script:Markers[$Number - 1] }
        }
        GetResorceConsumption
        Should -Invoke Get-UsageAggregates -Times $Page -Exactly -ParameterFilter { ($ReportedEndTime - $ReportedStartTime).Days -gt 1 }
        $Written = @((Import-Csv -Path $Global:ConsumptionFileCsv).ResourceId)
        $Written.Count | Should -Be ($Page - 1)
        @($Written | Select-Object -Unique).Count | Should -Be $Written.Count
        @($Global:ConsumptionFailedSubs).Count | Should -Be 1
        $Entry = $Global:ConsumptionFailedSubs[0]
        $Entry.Message | Should -BeExactly ('Azure sent the same next-page marker a second time, so this page and any page after it were not used (stopped at consumption page {0}, after {1} record(s); this subscription''s consumption is INCOMPLETE)' -f $Page, ($Page - 1))
        $Entry.Complete | Should -BeFalse
        $Entry.PageAtFailure | Should -Be $Page
        $Entry.RecordsCollected | Should -Be ($Page - 1)
        $Global:ConsumptionRecordCount | Should -Be ($Page - 1)
    }

    It 'collects the subscription when Azure sends a next-page marker again and the reported days, read one by one, hold the same usage: <Case>' -ForEach @(
        @{ Case = 'the rows are whole'; Missing = $false; Failed = 0 }
        @{ Case = 'a page is missing'; Missing = $true; Failed = 1 }
    ) {
        $script:ConsumptionWindow = Get-ConsumptionWindow -Now ([datetime]'2026-10-27T10:00:00')
        # The answer to the marker is the page it came with: Azure leads back to it.
        $script:FirstPage = New-DatedUsagePage -Count 3 -FirstDay ([datetime]'2026-10-01') -LastDay ([datetime]'2026-10-20') -Token 'page-2'
        $script:Bill = @($script:FirstPage) + @(if ($Missing) { New-DatedUsagePage -Count 1 -FirstDay ([datetime]'2026-10-20') -LastDay ([datetime]'2026-10-20') -Group 'rg-more' })
        Mock Get-UsageAggregates {
            if (($ReportedEndTime - $ReportedStartTime).Days -eq 1) { return New-DayPage -Page $script:Bill -Day $ReportedStartTime }
            $script:FirstPage
        }
        GetResorceConsumption
        @($Global:ConsumptionFailedSubs | Where-Object { $null -ne $_ }).Count | Should -Be $Failed
        @(Import-Csv -Path $Global:ConsumptionFileCsv).Count | Should -Be 3
        $Global:ConsumptionRecordCount | Should -Be 3
        Should -Invoke Get-UsageAggregates -Times 2 -Exactly -ParameterFilter { ($ReportedEndTime - $ReportedStartTime).Days -gt 1 }
        Should -Invoke Write-Log -Times (1 - $Failed) -Exactly -ParameterFilter { $NoConsole -and $ToDebugLog -and $Message -ceq 'Consumption for Alpha: Azure sent the same next-page marker a second time, so this page and any page after it were not used. The 30 reported days, read one by one, hold the same usage as the pull.' }
        # The last page read had a next-page marker, so the line of a full page without one would be wrong here.
        Should -Invoke Write-Log -Times 0 -Exactly -ParameterFilter { $Message -match 'had no next-page marker' }
    }

    It 'collects the subscription when Azure sends a marker of the check again and the reported days, read one by one, hold the same usage' {
        $script:ConsumptionWindow = Get-ConsumptionWindow -Now ([datetime]'2026-10-27T10:00:00')
        $script:FullPage = New-DatedUsagePage -Count 1000 -FirstDay ([datetime]'2026-10-01') -LastDay ([datetime]'2026-10-20') -LastDayRows 40
        $script:CheckPage = New-DatedUsagePage -Count 10 -FirstDay ([datetime]'2026-10-20') -LastDay ([datetime]'2026-10-20') -Token 'check-2'
        Mock Get-UsageAggregates {
            if (($ReportedEndTime - $ReportedStartTime).Days -eq 1) { return New-DayPage -Page $script:FullPage -Day $ReportedStartTime }
            if ($ReportedStartTime -eq $script:ConsumptionWindow.Start) { return $script:FullPage }
            $script:CheckPage
        }
        GetResorceConsumption
        # The last page of the pull was full and had no marker, so the line of its check is right here.
        Should -Invoke Write-Log -Times 1 -Exactly -ParameterFilter { $NoConsole -and $ToDebugLog -and $Message -ceq 'Consumption for Alpha: the last usage page was full and had no next-page marker; the check of the days from 2026-10-20 to 2026-10-26 (1 page(s)) found no usage after 2026-10-20, the last usage day read, so the pull is complete.' }
        @($Global:ConsumptionFailedSubs | Where-Object { $null -ne $_ }).Count | Should -Be 0
        $Global:ConsumptionRecordCount | Should -Be 1000
        @(Import-Csv -Path $Global:ConsumptionFileCsv).Count | Should -Be 1000
    }

    It 'takes two markers that differ in letter case only as two pages' {
        $script:ConsumptionWindow = Get-ConsumptionWindow -Now ([datetime]'2026-10-27T10:00:00')
        $script:Calls = 0
        Mock Get-UsageAggregates {
            $script:Calls++
            [pscustomobject]@{ UsageAggregations = @(New-UsageRow -ResourceUri '/subscriptions/sub-a/resourceGroups/rg-one/providers/Microsoft.Network/networkSecurityGroups/nsg-1'); ContinuationToken = @('AbC=', 'aBc=', $null)[$script:Calls - 1] }
        }
        GetResorceConsumption
        @($Global:ConsumptionFailedSubs).Count | Should -Be 0
        $Global:ConsumptionRecordCount | Should -Be 3
    }

    It 'reads the next subscription whole when Azure sends it a marker the subscription before it had' {
        $script:ConsumptionWindow = Get-ConsumptionWindow -Now ([datetime]'2026-10-27T10:00:00')
        $script:SubscriptionID = $null
        $Global:Subscriptions = @([pscustomobject]@{ Id = 'sub-a'; Name = 'Alpha' }, [pscustomobject]@{ Id = 'sub-b'; Name = 'Beta' })
        $script:ContextSub = $null
        Mock Set-AzContext { $script:ContextSub = $Subscription; [pscustomobject]@{ Subscription = [pscustomobject]@{ Id = $Subscription } } }
        Mock Get-AzContext { [pscustomobject]@{ Subscription = [pscustomobject]@{ Id = $script:ContextSub } } }
        Mock Get-UsageAggregates {
            $Next = if ($ContinuationToken) { $null } else { 'page-2' }
            [pscustomobject]@{ UsageAggregations = @(New-UsageRow -ResourceUri ('/subscriptions/{0}/resourceGroups/rg-one/providers/Microsoft.Network/networkSecurityGroups/nsg-1' -f $script:ContextSub)); ContinuationToken = $Next }
        }
        GetResorceConsumption
        @($Global:ConsumptionFailedSubs).Count | Should -Be 0
        $Global:ConsumptionRecordCount | Should -Be 4
    }

    It 'reads at most 10,000 usage pages for one subscription unless told otherwise' {
        $Limit = @($script:CollectionAst.Parameters | Where-Object { $_.Name.VariablePath.UserPath -eq 'MaxPages' })
        $Limit.Count | Should -Be 1
        $Limit[0].DefaultValue.Extent.Text | Should -Be '10000'
    }

    # Azure can end the usage pages early: a full page of 1000 rows with no
    # next-page marker, while it holds more usage. The window here is 2026-09-26 to
    # 2026-10-26.
    It 'records the subscription incomplete when its last page is full, has no next-page marker, and Azure has usage after the last usage day read' {
        $script:ConsumptionWindow = Get-ConsumptionWindow -Now ([datetime]'2026-10-27T10:00:00')
        $script:FullPage = New-DatedUsagePage -Count 1000 -FirstDay ([datetime]'2026-10-01') -LastDay ([datetime]'2026-10-03')
        $script:LaterPage = New-DatedUsagePage -Count 2 -FirstDay ([datetime]'2026-10-03') -LastDay ([datetime]'2026-10-05')
        Mock Get-UsageAggregates {
            if ($ReportedStartTime -eq $script:ConsumptionWindow.Start) { return $script:FullPage }
            $script:LaterPage
        }
        GetResorceConsumption
        @($Global:ConsumptionFailedSubs).Count | Should -Be 1
        $Entry = $Global:ConsumptionFailedSubs[0]
        $Entry.Message | Should -Match 'Azure ended the usage pages early: a full page of 1000 rows came with no next-page marker, but Azure has usage after 2026-10-03, the last usage day read'
        $Entry.Message | Should -Match 'stopped at consumption page 2, after 1000 record\(s\); this subscription''s consumption is INCOMPLETE'
        $Entry.Complete | Should -BeFalse
        $Entry.PageAtFailure | Should -Be 2
        $Entry.RecordsCollected | Should -Be 1000
        $Global:ConsumptionRecordCount | Should -Be 1000
        # The rows of the check are not written: the next run reads the subscription again whole.
        @(Import-Csv -Path $Global:ConsumptionFileCsv).Count | Should -Be 1000
    }

    It 'tells what to do next in the words of the retry limit when the usage pages ended early' {
        $script:ConsumptionWindow = Get-ConsumptionWindow -Now ([datetime]'2026-10-27T10:00:00')
        $script:FullPage = New-DatedUsagePage -Count 1000 -FirstDay ([datetime]'2026-10-01') -LastDay ([datetime]'2026-10-03')
        $script:LaterPage = New-DatedUsagePage -Count 1 -FirstDay ([datetime]'2026-10-04') -LastDay ([datetime]'2026-10-04')
        Mock Get-UsageAggregates {
            if ($ReportedStartTime -eq $script:ConsumptionWindow.Start) { return $script:FullPage }
            $script:LaterPage
        }
        GetResorceConsumption
        @($Global:ConsumptionFailedSubs).Count | Should -Be 1
        $Message = $Global:ConsumptionFailedSubs[0].Message
        $Message | Should -Match 'Run the same command again to read it again; with Run-AllSubscriptions\.ps1, run the command the end of the run names, and a subscription that fails 3 runs in a row is not collected again by a run that continues \(Retry Limit Reached\), and the run says so\.'
        # The advice is the same in every run (ResourceInventory.ps1 takes no -Fresh), and the
        # wrapper prints it as it is under Consumption Failures. When a run that continues is
        # not safe, the end of the run names only -Fresh, so the advice names no switch of the
        # wrapper.
        $Message | Should -Not -Match 'without -Fresh'
        # The same rule as the wrapper's own line (Get-ConsumptionFailedAdvice) and limit (Get-RetryLimitedAttempts).
        $Wrapper = Get-Content -LiteralPath (Join-Path $script:RepoRoot 'Functions/RunAllSubscriptions.Functions.ps1') -Raw
        $Wrapper | Should -Match ([regex]::Escape('A subscription that fails 3 runs in a row is not collected again by a run that continues this one (Retry Limit Reached)'))
        $Wrapper | Should -Match '\$RetryLimit = 3\b'
    }

    It 'records it incomplete the same way after a full page and an empty answer with no next-page marker' {
        $script:ConsumptionWindow = Get-ConsumptionWindow -Now ([datetime]'2026-10-27T10:00:00')
        $script:FullPage = New-DatedUsagePage -Count 1000 -FirstDay ([datetime]'2026-10-01') -LastDay ([datetime]'2026-10-03') -Token 'page-2'
        $script:EmptyPage = [pscustomobject]@{ UsageAggregations = @(); ContinuationToken = $null }
        $script:LaterPage = New-DatedUsagePage -Count 1 -FirstDay ([datetime]'2026-10-04') -LastDay ([datetime]'2026-10-04')
        Mock Get-UsageAggregates {
            if ($ReportedStartTime -ne $script:ConsumptionWindow.Start) { return $script:LaterPage }
            if ($ContinuationToken -eq 'page-2') { return $script:EmptyPage }
            $script:FullPage
        }
        GetResorceConsumption
        @($Global:ConsumptionFailedSubs).Count | Should -Be 1
        $Global:ConsumptionFailedSubs[0].Message | Should -Match 'but Azure has usage after 2026-10-03, the last usage day read'
        $Global:ConsumptionFailedSubs[0].Message | Should -Match 'stopped at consumption page 3, after 1000 record\(s\)'
        $Global:ConsumptionFailedSubs[0].PageAtFailure | Should -Be 3
    }

    It 'records it incomplete, naming the check, when the check for later usage fails' {
        $script:ConsumptionWindow = Get-ConsumptionWindow -Now ([datetime]'2026-10-27T10:00:00')
        $script:FullPage = New-DatedUsagePage -Count 1000 -FirstDay ([datetime]'2026-10-01') -LastDay ([datetime]'2026-10-03')
        Mock Start-Sleep { }
        Mock Get-UsageAggregates {
            if ($ReportedStartTime -eq $script:ConsumptionWindow.Start) { return $script:FullPage }
            throw 'stand-in: the check request was refused (403 Forbidden)'
        }
        GetResorceConsumption
        Should -Invoke Get-UsageAggregates -Times 2 -Exactly
        @($Global:ConsumptionFailedSubs).Count | Should -Be 1
        $Global:ConsumptionFailedSubs[0].Message | Should -Match 'a full page of 1000 rows came with no next-page marker, and the check for usage from 2026-10-03, the last usage day read, failed: stand-in: the check request was refused \(403 Forbidden\)'
        $Global:ConsumptionFailedSubs[0].Message | Should -Match 'stopped at consumption page 2, after 1000 record\(s\)'
        $Global:ConsumptionFailedSubs[0].RecordsCollected | Should -Be 1000
    }

    It 'names the failed write of the Marketplace rows, not the check, when the check after a full page with Marketplace usage found no later usage' {
        $script:ConsumptionWindow = Get-ConsumptionWindow -Now ([datetime]'2026-10-27T10:00:00')
        # A full page whose first two rows are bare usage (no category) that a
        # Marketplace row covers: they are left out of the page written.
        $script:FullPage = New-DatedUsagePage -Count 1000 -FirstDay ([datetime]'2026-10-01') -LastDay ([datetime]'2026-10-03')
        foreach ($Row in $script:FullPage.UsageAggregations[0, 1]) { $Row.Properties.MeterCategory = '' }
        $script:CheckPage = New-DatedUsagePage -Count 3 -FirstDay ([datetime]'2026-10-02') -LastDay ([datetime]'2026-10-03')
        Mock Get-MarketplaceConsumptionRows {
            $Rows = [System.Collections.Generic.List[object]]::new()
            foreach ($Index in 0, 1)
            {
                $Rows.Add([pscustomobject]@{ RawResourceId = ('/subscriptions/sub-a/resourceGroups/rg-one/providers/Microsoft.Network/networkSecurityGroups/nsg-{0}' -f $Index); MeterId = 'meter-1'; UsageDay = '2026-10-01' })
            }
            , $Rows
        }
        Mock Export-MarketplaceConsumption { throw 'stand-in: the consumption file could not be written (disk full)' }
        Mock Get-UsageAggregates {
            if ($ReportedStartTime -eq $script:ConsumptionWindow.Start) { return $script:FullPage }
            $script:CheckPage
        }
        GetResorceConsumption
        Should -Invoke Get-UsageAggregates -Times 2 -Exactly
        Should -Invoke Write-Log -Times 1 -Exactly -ParameterFilter { $NoConsole -and $ToDebugLog -and $Message -match 'found no usage after 2026-10-03, the last usage day read' }
        Should -Invoke Export-MarketplaceConsumption -Times 1 -Exactly
        @(Import-Csv -Path $Global:ConsumptionFileCsv).Count | Should -Be 998
        @($Global:ConsumptionFailedSubs).Count | Should -Be 1
        $Entry = $Global:ConsumptionFailedSubs[0]
        $Entry.Complete | Should -BeFalse
        $Entry.Message | Should -Match 'stand-in: the consumption file could not be written \(disk full\) \(stopped at consumption page 2, after 998 record\(s\); this subscription''s consumption is INCOMPLETE\)'
        $Entry.Message | Should -Not -Match 'the check for usage'
        $Entry.Message | Should -Not -Match 'ended early'
        $Entry.Message | Should -Not -Match 'fails 3 runs in a row'
    }

    It 'collects a subscription whose last page is full when one check from the last usage day read finds as many rows of that day and no later usage' {
        $script:ConsumptionWindow = Get-ConsumptionWindow -Now ([datetime]'2026-10-27T10:00:00')
        $script:FullPage = New-DatedUsagePage -Count 1000 -FirstDay ([datetime]'2026-10-01') -LastDay ([datetime]'2026-10-03') -LastDayRows 40
        # The rows of the last usage day, and two reported late of a day before it.
        $script:CheckPage = New-DatedUsagePage -Count 42 -FirstDay ([datetime]'2026-10-02') -LastDay ([datetime]'2026-10-03') -LastDayRows 40
        Mock Get-UsageAggregates {
            if ($ReportedStartTime -eq $script:ConsumptionWindow.Start) { return $script:FullPage }
            $script:CheckPage
        }
        GetResorceConsumption
        @($Global:ConsumptionFailedSubs).Count | Should -Be 0
        $Global:ConsumptionRecordCount | Should -Be 1000
        @(Import-Csv -Path $Global:ConsumptionFileCsv).Count | Should -Be 1000
        Should -Invoke Get-UsageAggregates -Times 2 -Exactly
        Should -Invoke Get-UsageAggregates -Times 1 -Exactly -ParameterFilter {
            $ReportedStartTime -eq [datetime]'2026-10-03' -and $ReportedStartTime.Kind -eq [System.DateTimeKind]::Unspecified -and
            $ReportedEndTime -eq $script:ConsumptionWindow.End -and [string]::IsNullOrEmpty($ContinuationToken) -and
            $AggregationGranularity -eq 'Daily' -and $ShowDetails -eq $true
        }
        Should -Invoke Write-Log -Times 1 -Exactly -ParameterFilter { $NoConsole -and $ToDebugLog -and $Message -ceq 'Consumption check: the pull read 40 row(s) of 2026-10-03, the last usage day read; the check read 40 row(s) of that day.' }
        Should -Invoke Write-Log -Times 1 -Exactly -ParameterFilter { $NoConsole -and $ToDebugLog -and $Message -ceq 'Consumption for Alpha: the last usage page was full and had no next-page marker; the check of the days from 2026-10-03 to 2026-10-26 (1 page(s)) found no usage after 2026-10-03, the last usage day read, so the pull is complete.' }
    }

    # The pull ends inside its last usage day: the rest of that day is missing, and no later day may be there to show it.
    It 'records the subscription incomplete when Azure has more rows of the last usage day read than the pull holds (<Case>)' -ForEach @(
        @{ Case = 'a day inside the window'; Day = '2026-10-03'; Empty = $false; Page = 2 }
        @{ Case = 'the last day of the window'; Day = '2026-10-25'; Empty = $false; Page = 2 }
        @{ Case = 'an empty answer after the full page'; Day = '2026-10-03'; Empty = $true; Page = 3 }
    ) {
        $script:ConsumptionWindow = Get-ConsumptionWindow -Now ([datetime]'2026-10-27T10:00:00')
        $script:FullPage = New-DatedUsagePage -Count 1000 -FirstDay ([datetime]'2026-10-01') -LastDay ([datetime]$Day) -LastDayRows 40 -Token $(if ($Empty) { 'page-2' })
        $script:EmptyPage = [pscustomobject]@{ UsageAggregations = @(); ContinuationToken = $null }
        $script:CheckPage = New-DatedUsagePage -Count 41 -FirstDay ([datetime]$Day) -LastDay ([datetime]$Day)
        Mock Get-UsageAggregates {
            if ($ReportedStartTime -ne $script:ConsumptionWindow.Start) { return $script:CheckPage }
            if ($ContinuationToken -eq 'page-2') { return $script:EmptyPage }
            $script:FullPage
        }
        GetResorceConsumption
        @($Global:ConsumptionFailedSubs).Count | Should -Be 1
        $Entry = $Global:ConsumptionFailedSubs[0]
        $Entry.Message | Should -Match ('^Azure ended the usage pages early: a full page of 1000 rows came with no next-page marker, but Azure has more than the 40 row\(s\) read of {0}, the last usage day read \(stopped at consumption page {1}, after 1000 record\(s\); this subscription''s consumption is INCOMPLETE\)' -f $Day, $Page)
        $Entry.Complete | Should -BeFalse
        @(Import-Csv -Path $Global:ConsumptionFileCsv).Count | Should -Be 1000
        Should -Invoke Write-Log -Times 0 -Exactly -ParameterFilter { $Message -match 'pull is complete|same usage as the pull' }
    }

    # Such a check proves nothing about the pull. The wrapper keeps the subscription on the retry list with this
    # reason, up to its retry limit (RetryLimit.Tests.ps1).
    It 'records the subscription incomplete, as pages that may have ended early, when the check <Case>' -ForEach @(
        @{ Case = 'reads fewer rows of the last usage day than the pull'; Rows = 38; LastDayRows = 38; Read = 38; Reason = 'the check read 38 row(s) of that day, fewer than the 40 the pull read' }
        @{ Case = 'ends on a full page with no next-page marker'; Rows = 1000; LastDayRows = 40; Read = 40; Reason = 'the check ended on a full page with no next-page marker too' }
        @{ Case = 'reads no row at all'; Rows = 0; LastDayRows = 0; Read = 0; Reason = 'the check read 0 row(s) of that day, fewer than the 40 the pull read' }
    ) {
        . (Join-Path $script:RepoRoot 'Functions/RunAllSubscriptions.Functions.ps1')
        $script:ConsumptionWindow = Get-ConsumptionWindow -Now ([datetime]'2026-10-27T10:00:00')
        $script:FullPage = New-DatedUsagePage -Count 1000 -FirstDay ([datetime]'2026-10-01') -LastDay ([datetime]'2026-10-03') -LastDayRows 40
        $script:CheckPage = New-DatedUsagePage -Count $Rows -FirstDay ([datetime]'2026-10-02') -LastDay ([datetime]'2026-10-03') -LastDayRows $LastDayRows
        Mock Get-UsageAggregates {
            if ($ReportedStartTime -eq $script:ConsumptionWindow.Start) { return $script:FullPage }
            $script:CheckPage
        }
        GetResorceConsumption
        Should -Invoke Get-UsageAggregates -Times 2 -Exactly -ParameterFilter { ($ReportedEndTime - $ReportedStartTime).Days -gt 1 }
        @($Global:ConsumptionFailedSubs).Count | Should -Be 1
        $Entry = $Global:ConsumptionFailedSubs[0]
        $Start = 'The usage pages may have ended early: a full page of 1000 rows came with no next-page marker, and the check for usage from 2026-10-03, the last usage day read, failed: ' + $Reason + ' (stopped at consumption page 2, after 1000 record(s); this subscription''s consumption is INCOMPLETE)'
        $Entry.Message.StartsWith($Start, [System.StringComparison]::Ordinal) | Should -BeTrue -Because $Entry.Message
        $Entry.Complete | Should -BeFalse
        (Get-IncompleteDataReason -ConsumptionEntries @($Entry)).StartsWith('Consumption incomplete: ' + $Start, [System.StringComparison]::Ordinal) | Should -BeTrue
        $script:Counts = 'Consumption check: the pull read 40 row(s) of 2026-10-03, the last usage day read; the check read {0} row(s) of that day.' -f $Read
        Should -Invoke Write-Log -Times 1 -Exactly -ParameterFilter { $NoConsole -and $ToDebugLog -and $Message -ceq $script:Counts }
        Should -Invoke Write-Log -Times 0 -Exactly -ParameterFilter { $Message -match 'pull is complete|same usage as the pull' }
    }

    It 'records the subscription incomplete, as pages that may have ended early, when the check ends on an empty answer after a full page with a next-page marker' {
        $script:ConsumptionWindow = Get-ConsumptionWindow -Now ([datetime]'2026-10-27T10:00:00')
        $script:FullPage = New-DatedUsagePage -Count 1000 -FirstDay ([datetime]'2026-10-01') -LastDay ([datetime]'2026-10-03') -LastDayRows 40
        # As many rows of the last usage day as the pull read, so only the full page speaks against it.
        $script:CheckPage = New-DatedUsagePage -Count 1000 -FirstDay ([datetime]'2026-10-02') -LastDay ([datetime]'2026-10-03') -LastDayRows 40 -Token 'check-2'
        $script:EmptyPage = [pscustomobject]@{ UsageAggregations = @(); ContinuationToken = $null }
        Mock Get-UsageAggregates {
            if ($ReportedStartTime -eq $script:ConsumptionWindow.Start) { return $script:FullPage }
            if ($ContinuationToken -eq 'check-2') { return $script:EmptyPage }
            $script:CheckPage
        }
        GetResorceConsumption
        Should -Invoke Get-UsageAggregates -Times 3 -Exactly -ParameterFilter { ($ReportedEndTime - $ReportedStartTime).Days -gt 1 }
        @($Global:ConsumptionFailedSubs).Count | Should -Be 1
        $Global:ConsumptionFailedSubs[0].Complete | Should -BeFalse
        $Global:ConsumptionFailedSubs[0].Message | Should -Match '^The usage pages may have ended early: .* the last usage day read, failed: the check ended on a full page with no next-page marker too \(stopped at consumption page 3, after 1000 record\(s\)'
        Should -Invoke Write-Log -Times 0 -Exactly -ParameterFilter { $Message -match 'pull is complete|same usage as the pull' }
    }

    # The check leaves the pull in doubt; the 30 reported days of the window, read one by one, can settle it.
    It 'collects the subscription when the check <Case> and the reported days, read one by one, hold the same usage' -ForEach @(
        @{ Case = 'reads fewer rows of the last usage day'; Rows = 38; LastDayRows = 38; Group = $null; Written = 1000; Doubt = 'the check read 38 row(s) of that day, fewer than the 40 the pull read' }
        @{ Case = 'ends on a full page'; Rows = 1000; LastDayRows = 40; Group = $null; Written = 1000; Doubt = 'the check ended on a full page with no next-page marker too' }
        @{ Case = 'ends on a full page, in a run for another resource group,'; Rows = 1000; LastDayRows = 40; Group = 'rg-two'; Written = 0; Doubt = 'the check ended on a full page with no next-page marker too' }
    ) {
        $script:ConsumptionWindow = Get-ConsumptionWindow -Now ([datetime]'2026-10-27T10:00:00')
        $script:ResourceGroup = $Group
        $script:FullPage = New-DatedUsagePage -Count 1000 -FirstDay ([datetime]'2026-10-01') -LastDay ([datetime]'2026-10-20') -LastDayRows 500
        $script:Split = $script:FullPage.UsageAggregations[0].Properties
        $script:Said = [System.Collections.Generic.List[string]]::new()
        Mock Write-Log { $script:Said.Add($Message) }
        for ($i = 0; $i -lt 460; $i++) { $script:FullPage.UsageAggregations[500 + $i].Properties.UsageStartTime = [datetime]'2026-10-02'; $script:FullPage.UsageAggregations[500 + $i].Properties.UsageEndTime = [datetime]'2026-10-03' }
        $script:CheckPage = New-DatedUsagePage -Count $Rows -FirstDay ([datetime]'2026-10-19') -LastDay ([datetime]'2026-10-20') -LastDayRows $LastDayRows
        Mock Get-UsageAggregates {
            if ($ReportedStartTime -eq $script:ConsumptionWindow.Start -and $ReportedEndTime -eq $script:ConsumptionWindow.End) { return $script:FullPage }
            if ($ReportedEndTime -eq $script:ConsumptionWindow.End -and $ReportedStartTime -ne [datetime]'2026-10-25') { return $script:CheckPage }
            # Part of the first row is reported four days late: one row of the window, two rows of its days.
            $Page = New-DayPage -Page $script:FullPage -Day $ReportedStartTime
            if ($ReportedStartTime -eq [datetime]'2026-10-05' -or $ReportedStartTime -eq [datetime]'2026-10-01')
            {
                $Part = $script:Split.PSObject.Copy()
                $Part.Quantity = if ($ReportedStartTime -eq [datetime]'2026-10-05') { 0.25 } else { 0.75 }
                $Page.UsageAggregations = @($Page.UsageAggregations | Select-Object -Skip 1) + [pscustomobject]@{ Properties = $Part }
            }
            $Page
        }
        GetResorceConsumption
        @($Global:ConsumptionFailedSubs).Count | Should -Be 0
        $Global:ConsumptionRecordCount | Should -Be $Written
        Should -Invoke Get-UsageAggregates -Times 30 -Exactly -ParameterFilter { ($ReportedEndTime - $ReportedStartTime).Days -eq 1 -and $ReportedStartTime.Kind -eq 'Unspecified' -and $ReportedStartTime.TimeOfDay.Ticks -eq 0 -and $ShowDetails -and $AggregationGranularity -eq 'Daily' }
        foreach ($Offset in 0..29)
        {
            $script:Day = $script:ConsumptionWindow.Start.AddDays($Offset)
            Should -Invoke Get-UsageAggregates -Times 1 -Exactly -ParameterFilter { $ReportedStartTime -eq $script:Day -and $ReportedEndTime -eq $script:Day.AddDays(1) }
        }
        $script:Line = 'Consumption for Alpha: {0}. The 30 reported days, read one by one, hold the same usage as the pull.' -f $Doubt
        Should -Invoke Write-Log -Times 1 -Exactly -ParameterFilter { $NoConsole -and $ToDebugLog -and $Message -ceq $script:Line }
        # The check itself saw no later usage, so its line comes too, after the line of the days.
        $script:CheckLine = 'Consumption for Alpha: the last usage page was full and had no next-page marker; the check of the days from 2026-10-20 to 2026-10-26 (1 page(s)) found no usage after 2026-10-20, the last usage day read, so the pull is complete.'
        Should -Invoke Write-Log -Times 1 -Exactly -ParameterFilter { $NoConsole -and $ToDebugLog -and $Message -ceq $script:CheckLine }
        @($script:Said | Where-Object { $_ -in $script:Line, $script:CheckLine }) | Should -Be @($script:Line, $script:CheckLine)
        # Only the line of the check calls the pull complete: the check of the newest usage comes after the line of the days.
        @($script:Said | Where-Object { $_ -match 'pull is complete' }) | Should -Be @($script:CheckLine)
    }

    It 'keeps the subscription incomplete when the reported days, read one by one, do not settle the doubt: <Case>' -ForEach @(
        @{ Case = 'a day has more usage'; Days = 30; Reason = '1 usage row(s) are not the same'; Change = { param($Page) $Page.UsageAggregations[0].Properties.Quantity += 1 } }
        @{ Case = 'a day has less usage'; Days = 30; Reason = '1 usage row(s) are not the same'; Change = { param($Page) $Page.UsageAggregations[0].Properties.Quantity -= 0.5 } }
        @{ Case = 'a day lacks a row'; Days = 30; Reason = '1 usage row(s) are not the same'; Change = { param($Page) $Page.UsageAggregations = @($Page.UsageAggregations | Select-Object -Skip 1) } }
        @{ Case = 'a day has a row the pull does not have'; Days = 30; Reason = '1 usage row(s) are not the same'; Change = { param($Page) $Page.UsageAggregations = @($Page.UsageAggregations) + (New-UsageRow -ResourceUri 'x') } }
        @{ Case = 'a day has a row twice'; Days = 30; Reason = '1 usage row(s) are not the same'; Change = { param($Page) $Page.UsageAggregations = @($Page.UsageAggregations) + $Page.UsageAggregations[0] } }
        @{ Case = 'a row of a day has no quantity'; Days = 30; Reason = 'the rows of the days cannot be added up'; Change = { param($Page) $Page.UsageAggregations[0].Properties.Quantity = $null } }
        @{ Case = 'a day ends on a full page'; Days = 6; Reason = 'the usage of 2026-10-01 ended on a full page with no next-page marker'; Change = { param($Page) $Page.UsageAggregations = @($Page.UsageAggregations) + @(1..40 | ForEach-Object { New-UsageRow -ResourceUri "y$_" }) } }
        @{ Case = 'a day has a marker sent twice'; Days = 7; Reason = 'Azure sent a next-page marker of 2026-10-01 a second time'; Change = { param($Page) $Page.ContinuationToken = 'same' } }
        # The pull does not have the usage of that day, and an answer with no row would be the same as the pull.
        @{ Case = 'a day the pull has no usage of comes back with nothing at all'; Days = 15; Reason = 'no answer for 2026-10-07 (Azure gave back nothing)'; Change = { }; Nothing = '2026-10-07' }
        @{ Case = 'a day is refused'; Days = 6; Reason = 'no answer for 2026-10-01 (stand-in: refused (403 Forbidden))'; Change = $null }
    ) {
        $script:ConsumptionWindow = Get-ConsumptionWindow -Now ([datetime]'2026-10-27T10:00:00')
        $script:FullPage = New-DatedUsagePage -Count 1000 -FirstDay ([datetime]'2026-10-01') -LastDay ([datetime]'2026-10-20') -LastDayRows 40
        $script:CheckPage = New-DatedUsagePage -Count 1000 -FirstDay ([datetime]'2026-10-19') -LastDay ([datetime]'2026-10-20') -LastDayRows 40
        # A copy of the rows of 2026-10-01, changed as the case says.
        $script:OnePage = [pscustomobject]@{ UsageAggregations = @($script:FullPage.UsageAggregations | Select-Object -First 960 | ForEach-Object { [pscustomobject]@{ Properties = $_.Properties.PSObject.Copy() } }); ContinuationToken = $null }
        if ($null -ne $Change) { & $Change $script:OnePage } else { $script:OnePage = $null }
        $script:NoAnswerDay = $Nothing
        Mock Start-Sleep { }
        Mock Get-UsageAggregates {
            if ($script:NoAnswerDay -and $ReportedStartTime -eq [datetime]$script:NoAnswerDay) { return $null }
            if ($ReportedStartTime -eq $script:ConsumptionWindow.Start -and $ReportedEndTime -eq $script:ConsumptionWindow.End) { return $script:FullPage }
            if ($ReportedEndTime -eq $script:ConsumptionWindow.End -and $ReportedStartTime -ne [datetime]'2026-10-25') { return $script:CheckPage }
            if ($ReportedStartTime -ne [datetime]'2026-10-01') { return New-DayPage -Page $script:FullPage -Day $ReportedStartTime }
            if ($null -eq $script:OnePage) { throw 'stand-in: refused (403 Forbidden)' }
            $script:OnePage
        }
        GetResorceConsumption
        @($Global:ConsumptionFailedSubs).Count | Should -Be 1
        $Global:ConsumptionFailedSubs[0].Message | Should -Match '^The usage pages may have ended early: .* failed: the check ended on a full page with no next-page marker too \(stopped at consumption page 2, after 1000 record\(s\)'
        # No day after the one that leaves a doubt is asked for.
        Should -Invoke Get-UsageAggregates -Times $Days -Exactly -ParameterFilter { ($ReportedEndTime - $ReportedStartTime).Days -eq 1 }
        $script:Line = 'Consumption for Alpha: the check ended on a full page with no next-page marker too. The reported days, read one by one, do not settle it: {0}.' -f $Reason
        Should -Invoke Write-Log -Times 1 -Exactly -ParameterFilter { $NoConsole -and $ToDebugLog -and $Message -ceq $script:Line }
        Should -Invoke Write-Log -Times 0 -Exactly -ParameterFilter { $Message -match 'pull is complete|same usage as the pull' }
    }

    It 'reads no day on its own for a pull that is not in doubt, nor for one Azure is seen to have cut: <Case>' -ForEach @(
        @{ Case = 'a check that finds the pull complete'; Check = 40; Failed = 0 }
        @{ Case = 'a check that finds more usage'; Check = 41; Failed = 1 }
    ) {
        $script:ConsumptionWindow = Get-ConsumptionWindow -Now ([datetime]'2026-10-27T10:00:00')
        $script:FullPage = New-DatedUsagePage -Count 1000 -FirstDay ([datetime]'2026-10-01') -LastDay ([datetime]'2026-10-20') -LastDayRows 40
        $script:CheckPage = New-DatedUsagePage -Count $Check -FirstDay ([datetime]'2026-10-20') -LastDay ([datetime]'2026-10-20')
        Mock Get-UsageAggregates { if ($ReportedStartTime -eq $script:ConsumptionWindow.Start) { $script:FullPage } else { $script:CheckPage } }
        GetResorceConsumption
        @($Global:ConsumptionFailedSubs | Where-Object { $null -ne $_ }).Count | Should -Be $Failed
        Should -Invoke Get-UsageAggregates -Times 0 -Exactly -ParameterFilter { $ReportedStartTime -lt [datetime]'2026-10-20' -and ($ReportedEndTime - $ReportedStartTime).Days -eq 1 }
    }

    It 'takes a day with no usage row as read, and a day with no answer as not read' {
        $script:NoAnswerDay = ''
        Mock Start-Sleep { }
        Mock Get-UsageAggregates { if ($script:NoAnswerDay -and $ReportedStartTime -eq [datetime]$script:NoAnswerDay) { $null } else { [pscustomobject]@{ UsageAggregations = @(); ContinuationToken = $null } } }
        $Days = @{ Subscription = $Global:Subscriptions[0]; Start = [datetime]'2026-10-01'; End = [datetime]'2026-10-04' }
        $Read = Read-ConsumptionDay @Days
        $Read.Settled | Should -BeTrue
        $Read.Days | Should -Be 3
        Test-ConsumptionPullWhole -RowSum (New-ConsumptionRowSum) -DayRead $Days -Doubt 'a doubt' | Should -BeTrue
        $script:NoAnswerDay = '2026-10-02'
        $Read = Read-ConsumptionDay @Days
        $Read.Settled | Should -BeFalse
        $Read.Days | Should -Be 1
        $Read.Reason | Should -BeExactly 'no answer for 2026-10-02 (Azure gave back nothing)'
        Test-ConsumptionPullWhole -RowSum (New-ConsumptionRowSum) -DayRead $Days -Doubt 'a doubt' | Should -BeFalse
    }

    It 'keeps no usage row past the most it may keep, and then settles nothing' {
        $RowSum = New-ConsumptionRowSum -Most 3
        Add-ConsumptionRowSum -RowSum $RowSum -Rows @((New-DatedUsagePage -Count 3 -FirstDay ([datetime]'2026-10-01') -LastDay ([datetime]'2026-10-02')).UsageAggregations.Properties)
        $RowSum.Full | Should -BeFalse
        $RowSum.Sums.Count | Should -Be 3
        Add-ConsumptionRowSum -RowSum $RowSum -Rows @((New-UsageRow -ResourceUri 'x').Properties)
        $RowSum.Full | Should -BeTrue
        $RowSum.Sums.Count | Should -Be 0
        Mock Read-ConsumptionDay { throw 'not expected' }
        Test-ConsumptionPullWhole -RowSum $RowSum -DayRead @{ Subscription = $Global:Subscriptions[0] } -Doubt 'a doubt' | Should -BeFalse
        Should -Invoke Write-Log -Times 1 -Exactly -ParameterFilter { $Message -ceq 'Consumption for Alpha: a doubt. The reported days, read one by one, do not settle it: the pull has more than 3 usage rows, so the days are not read.' }
    }

    It 'takes sums that differ only in the last digit as equal, and no more: <Case>' -ForEach @(
        @{ Case = 'the last of 28 digits'; Sum = '1.2345678901234567890123456789'; Other = '1.2345678901234567890123456788'; Apart = 0 }
        @{ Case = 'one part in 100,000,000,000,000'; Sum = '1'; Other = '1.00000000000001'; Apart = 0 }
        @{ Case = 'the same beside a refund'; Sum = '-1'; Other = '-1.00000000000001'; Apart = 0 }
        @{ Case = 'one part in a million'; Sum = '1000000'; Other = '1000001'; Apart = 1 }
        @{ Case = 'one part in a million of a refund'; Sum = '-1.000001'; Other = '-1'; Apart = 1 }
        @{ Case = 'nothing beside a small amount'; Sum = '0'; Other = '0.000000001'; Apart = 1 }
        @{ Case = 'zero on both sides'; Sum = '0'; Other = '0'; Apart = 0 }
        @{ Case = 'a refund beside a charge'; Sum = '-5'; Other = '5'; Apart = 1 }
    ) {
        $Two = @(foreach ($Text in $Sum, $Other)
            {
                $RowSum = New-ConsumptionRowSum
                Add-ConsumptionRowSum -RowSum $RowSum -Rows @((New-UsageRow -ResourceUri 'x' -Quantity ([decimal]::Parse($Text, [cultureinfo]::InvariantCulture))).Properties)
                $RowSum
            })
        Compare-ConsumptionRowSum -Left $Two[0] -Right $Two[1] | Should -Be $Apart
    }

    It 'counts every row of the last usage day in a -ResourceGroup run, in the pull and in the check, and writes only the rows of the group' {
        $script:ConsumptionWindow = Get-ConsumptionWindow -Now ([datetime]'2026-10-27T10:00:00')
        $script:ResourceGroup = 'rg-one'
        # The last usage day has 40 rows, 10 of them of the group.
        $script:FullPage = New-DatedUsagePage -Count 990 -FirstDay ([datetime]'2026-10-01') -LastDay ([datetime]'2026-10-03') -LastDayRows 30 -Group 'rg-two'
        $Own = New-DatedUsagePage -Count 10 -FirstDay ([datetime]'2026-10-03') -LastDay ([datetime]'2026-10-03')
        $script:FullPage.UsageAggregations = @($script:FullPage.UsageAggregations) + @($Own.UsageAggregations)
        $script:CheckPage = [pscustomobject]@{ UsageAggregations = @($script:FullPage.UsageAggregations | Where-Object { $_.Properties.UsageStartTime -eq [datetime]'2026-10-03' }); ContinuationToken = $null }
        $script:CheckPage.UsageAggregations.Count | Should -Be 40
        Mock Get-UsageAggregates {
            if ($ReportedStartTime -eq $script:ConsumptionWindow.Start) { return $script:FullPage }
            $script:CheckPage
        }
        GetResorceConsumption
        @($Global:ConsumptionFailedSubs).Count | Should -Be 0
        $Global:ConsumptionRecordCount | Should -Be 10
        @(Import-Csv -Path $Global:ConsumptionFileCsv).Count | Should -Be 10
        Should -Invoke Write-Log -Times 1 -Exactly -ParameterFilter { $Message -ceq 'Consumption check: the pull read 40 row(s) of 2026-10-03, the last usage day read; the check read 40 row(s) of that day.' }
    }

    It 'counts a last usage day of more than one page in the pull and in the check: <Case>' -ForEach @(
        @{ Case = 'the same rows, complete'; Rest = 300; Failed = 0 }
        @{ Case = 'one row more in Azure, incomplete'; Rest = 301; Failed = 1 }
    ) {
        $script:ConsumptionWindow = Get-ConsumptionWindow -Now ([datetime]'2026-10-27T10:00:00')
        $Day = [datetime]'2026-10-03'
        # 2300 rows of the last usage day: 300 on the first page, 1000 on each of the next two.
        $script:Pull = @{
            ''       = New-DatedUsagePage -Count 1000 -FirstDay ([datetime]'2026-10-02') -LastDay $Day -LastDayRows 300 -Token 'page-2'
            'page-2' = New-DatedUsagePage -Count 1000 -FirstDay $Day -LastDay $Day -Token 'page-3'
            'page-3' = New-DatedUsagePage -Count 1000 -FirstDay $Day -LastDay $Day
        }
        $script:Check = @{
            ''        = New-DatedUsagePage -Count 1000 -FirstDay $Day -LastDay $Day -Token 'check-2'
            'check-2' = New-DatedUsagePage -Count 1000 -FirstDay $Day -LastDay $Day -Token 'check-3'
            'check-3' = New-DatedUsagePage -Count $Rest -FirstDay $Day -LastDay $Day
        }
        Mock Get-UsageAggregates {
            if ($ReportedStartTime -eq $script:ConsumptionWindow.Start) { return $script:Pull[[string]$ContinuationToken] }
            $script:Check[[string]$ContinuationToken]
        }
        GetResorceConsumption
        Should -Invoke Get-UsageAggregates -Times 6 -Exactly
        $Global:ConsumptionRecordCount | Should -Be 3000
        @($Global:ConsumptionFailedSubs).Count | Should -Be $Failed
        if ($Failed)
        {
            $Global:ConsumptionFailedSubs[0].Message | Should -Match 'but Azure has more than the 2300 row\(s\) read of 2026-10-03, the last usage day read'
        }
        else
        {
            Should -Invoke Write-Log -Times 1 -Exactly -ParameterFilter { $Message -ceq 'Consumption check: the pull read 2300 row(s) of 2026-10-03, the last usage day read; the check read 2300 row(s) of that day.' }
            Should -Invoke Write-Log -Times 1 -Exactly -ParameterFilter { $Message -match '\(3 page\(s\)\) found no usage after 2026-10-03, the last usage day read, so the pull is complete' }
        }
    }

    It 'collects a subscription whose pull ends on an empty answer after a full page when the check finds as many rows of the last usage day' {
        $script:ConsumptionWindow = Get-ConsumptionWindow -Now ([datetime]'2026-10-27T10:00:00')
        $script:FullPage = New-DatedUsagePage -Count 1000 -FirstDay ([datetime]'2026-10-01') -LastDay ([datetime]'2026-10-03') -LastDayRows 40 -Token 'page-2'
        $script:EmptyPage = [pscustomobject]@{ UsageAggregations = @(); ContinuationToken = $null }
        $script:CheckPage = New-DatedUsagePage -Count 40 -FirstDay ([datetime]'2026-10-03') -LastDay ([datetime]'2026-10-03')
        Mock Get-UsageAggregates {
            if ($ReportedStartTime -ne $script:ConsumptionWindow.Start) { return $script:CheckPage }
            if ($ContinuationToken -eq 'page-2') { return $script:EmptyPage }
            $script:FullPage
        }
        GetResorceConsumption
        Should -Invoke Get-UsageAggregates -Times 3 -Exactly
        @($Global:ConsumptionFailedSubs).Count | Should -Be 0
        $Global:ConsumptionRecordCount | Should -Be 1000
        Should -Invoke Write-Log -Times 1 -Exactly -ParameterFilter { $Message -match 'found no usage after 2026-10-03, the last usage day read, so the pull is complete' }
    }

    It 'reads the next page of the check when its first page holds no later usage' {
        $script:ConsumptionWindow = Get-ConsumptionWindow -Now ([datetime]'2026-10-27T10:00:00')
        $script:FullPage = New-DatedUsagePage -Count 1000 -FirstDay ([datetime]'2026-10-01') -LastDay ([datetime]'2026-10-03')
        $script:CheckPage = New-DatedUsagePage -Count 3 -FirstDay ([datetime]'2026-10-02') -LastDay ([datetime]'2026-10-03') -Token 'check-2'
        $script:LaterPage = New-DatedUsagePage -Count 1 -FirstDay ([datetime]'2026-10-06') -LastDay ([datetime]'2026-10-06')
        Mock Get-UsageAggregates {
            if ($ReportedStartTime -eq $script:ConsumptionWindow.Start) { return $script:FullPage }
            if ($ContinuationToken -eq 'check-2') { return $script:LaterPage }
            $script:CheckPage
        }
        GetResorceConsumption
        Should -Invoke Get-UsageAggregates -Times 3 -Exactly
        Should -Invoke Get-UsageAggregates -Times 1 -Exactly -ParameterFilter { $ReportedStartTime -eq [datetime]'2026-10-03' -and $ContinuationToken -eq 'check-2' }
        @($Global:ConsumptionFailedSubs).Count | Should -Be 1
        $Global:ConsumptionFailedSubs[0].Message | Should -Match 'stopped at consumption page 3, after 1000 record\(s\)'
    }

    # Azure sends the rows in no order it documents.
    It 'checks from the latest usage day of the page, not the day of its last row, with a start time of no time zone' {
        $script:ConsumptionWindow = Get-ConsumptionWindow -Now ([datetime]'2026-10-27T10:00:00')
        $script:FullPage = New-DatedUsagePage -Count 1000 -FirstDay ([datetime]'2026-10-01') -LastDay ([datetime]'2026-10-02')
        # Azure's times can be marked as UTC; the window's are not.
        $script:FullPage.UsageAggregations[500].Properties.UsageStartTime = [datetime]::SpecifyKind([datetime]'2026-10-03', [System.DateTimeKind]::Utc)
        $script:CheckPage = New-DatedUsagePage -Count 1 -FirstDay ([datetime]'2026-10-03') -LastDay ([datetime]'2026-10-03')
        Mock Get-UsageAggregates {
            if ($ReportedStartTime -eq $script:ConsumptionWindow.Start) { return $script:FullPage }
            $script:CheckPage
        }
        GetResorceConsumption
        Should -Invoke Get-UsageAggregates -Times 1 -Exactly -ParameterFilter { $ReportedStartTime -eq [datetime]'2026-10-03' -and $ReportedStartTime.Kind -eq [System.DateTimeKind]::Unspecified }
        @($Global:ConsumptionFailedSubs).Count | Should -Be 0
        Should -Invoke Write-Log -Times 1 -Exactly -ParameterFilter { $Message -match 'found no usage after 2026-10-03, the last usage day read' }
    }

    It 'stops a check whose pages never end at the page limit and records the subscription incomplete' {
        $script:ConsumptionWindow = Get-ConsumptionWindow -Now ([datetime]'2026-10-27T10:00:00')
        $script:FullPage = New-DatedUsagePage -Count 1000 -FirstDay ([datetime]'2026-10-01') -LastDay ([datetime]'2026-10-03')
        # Rows of a day before the last usage day, so no page decides the check.
        $script:CheckPage = New-DatedUsagePage -Count 2 -FirstDay ([datetime]'2026-10-02') -LastDay ([datetime]'2026-10-02')
        $script:Calls = 0
        Mock Get-UsageAggregates {
            $script:Calls++
            # Ends a check with no limit, so the test fails instead of running on.
            if ($script:Calls -gt 50) { throw 'stand-in: the pages of the check did not stop (403 Forbidden)' }
            if ($ReportedStartTime -eq $script:ConsumptionWindow.Start) { return $script:FullPage }
            [pscustomobject]@{ UsageAggregations = $script:CheckPage.UsageAggregations; ContinuationToken = ('check-{0}' -f $script:Calls) }
        }
        GetResorceConsumption -MaxPages 3
        Should -Invoke Get-UsageAggregates -Times 3 -Exactly
        @($Global:ConsumptionFailedSubs).Count | Should -Be 1
        $Global:ConsumptionFailedSubs[0].Message | Should -Match 'the last usage day read, failed: Read the limit of 3 usage pages for one subscription; the usage API offered more, which were not read'
        $Global:ConsumptionFailedSubs[0].PageAtFailure | Should -Be 4
        $Global:ConsumptionFailedSubs[0].RecordsCollected | Should -Be 1000
    }

    It 'stops the check at the first next-page marker Azure sends again and records the subscription incomplete, naming the check' {
        $script:ConsumptionWindow = Get-ConsumptionWindow -Now ([datetime]'2026-10-27T10:00:00')
        $script:FullPage = New-DatedUsagePage -Count 1000 -FirstDay ([datetime]'2026-10-01') -LastDay ([datetime]'2026-10-03') -LastDayRows 3
        # Two rows of the last usage day: counted twice, they would look like more rows than the pull read.
        $script:CheckPage = New-DatedUsagePage -Count 2 -FirstDay ([datetime]'2026-10-03') -LastDay ([datetime]'2026-10-03') -Token 'check-next'
        $script:Calls = 0
        Mock Get-UsageAggregates {
            $script:Calls++
            # Ends a check with no guard, so the test fails instead of running on.
            if ($script:Calls -gt 50) { throw 'stand-in: the pages of the check did not stop (403 Forbidden)' }
            if ($ReportedStartTime -eq $script:ConsumptionWindow.Start) { return $script:FullPage }
            $script:CheckPage
        }
        GetResorceConsumption
        Should -Invoke Get-UsageAggregates -Times 3 -Exactly -ParameterFilter { ($ReportedEndTime - $ReportedStartTime).Days -gt 1 }
        @($Global:ConsumptionFailedSubs).Count | Should -Be 1
        $Global:ConsumptionFailedSubs[0].Message | Should -Match '^The usage pages may have ended early: .* the last usage day read, failed: Azure sent the same next-page marker a second time, so this page and any page after it were not used \(stopped at consumption page 3, after 1000 record\(s\)'
        $Global:ConsumptionFailedSubs[0].RecordsCollected | Should -Be 1000
        @(Import-Csv -Path $Global:ConsumptionFileCsv).Count | Should -Be 1000
    }

    It 'reads the check whole when Azure sends it a marker the pull had too' {
        $script:ConsumptionWindow = Get-ConsumptionWindow -Now ([datetime]'2026-10-27T10:00:00')
        $script:FirstPage = New-DatedUsagePage -Count 1000 -FirstDay ([datetime]'2026-10-01') -LastDay ([datetime]'2026-10-02') -Token 'page-2'
        $script:FullPage = New-DatedUsagePage -Count 1000 -FirstDay ([datetime]'2026-10-02') -LastDay ([datetime]'2026-10-03') -LastDayRows 40
        $script:CheckFirst = New-DatedUsagePage -Count 30 -FirstDay ([datetime]'2026-10-03') -LastDay ([datetime]'2026-10-03') -Token 'page-2'
        $script:CheckLast = New-DatedUsagePage -Count 10 -FirstDay ([datetime]'2026-10-03') -LastDay ([datetime]'2026-10-03')
        Mock Get-UsageAggregates {
            if ($ReportedStartTime -eq $script:ConsumptionWindow.Start) { if ($ContinuationToken) { return $script:FullPage } else { return $script:FirstPage } }
            if ($ContinuationToken) { $script:CheckLast } else { $script:CheckFirst }
        }
        GetResorceConsumption
        Should -Invoke Get-UsageAggregates -Times 4 -Exactly
        @($Global:ConsumptionFailedSubs).Count | Should -Be 0
        $Global:ConsumptionRecordCount | Should -Be 2000
    }

    It 'asks for no check when the last page is not full' {
        $script:ConsumptionWindow = Get-ConsumptionWindow -Now ([datetime]'2026-10-27T10:00:00')
        $script:Page = New-DatedUsagePage -Count 999 -FirstDay ([datetime]'2026-10-01') -LastDay ([datetime]'2026-10-03')
        Mock Get-UsageAggregates { $script:Page }
        GetResorceConsumption
        Should -Invoke Get-UsageAggregates -Times 1 -Exactly
        @($Global:ConsumptionFailedSubs).Count | Should -Be 0
        $Global:ConsumptionRecordCount | Should -Be 999
        Should -Invoke Write-Log -Times 0 -Exactly -ParameterFilter { $Message -match 'last usage day read' }
    }

    It 'asks for the check of that day when the last usage day read is the last day of the window, and collects the subscription when the check finds as many rows' {
        $script:ConsumptionWindow = Get-ConsumptionWindow -Now ([datetime]'2026-10-27T10:00:00')
        $script:FullPage = New-DatedUsagePage -Count 1000 -FirstDay ([datetime]'2026-10-24') -LastDay ([datetime]'2026-10-25') -LastDayRows 40
        $script:CheckPage = New-DatedUsagePage -Count 40 -FirstDay ([datetime]'2026-10-25') -LastDay ([datetime]'2026-10-25')
        Mock Get-UsageAggregates {
            if ($ReportedStartTime -eq $script:ConsumptionWindow.Start) { return $script:FullPage }
            $script:CheckPage
        }
        GetResorceConsumption
        Should -Invoke Get-UsageAggregates -Times 2 -Exactly
        Should -Invoke Get-UsageAggregates -Times 1 -Exactly -ParameterFilter { $ReportedStartTime -eq [datetime]'2026-10-25' -and $ReportedEndTime -eq [datetime]'2026-10-26' }
        @($Global:ConsumptionFailedSubs).Count | Should -Be 0
        $Global:ConsumptionRecordCount | Should -Be 1000
    }

    # The check of a full last page finds no more usage, but the usage of the last day of
    # the window can be missing all the same: the line on the check comes after both.
    It 'says that the pull is complete only when the newest usage is in it: <Case>' -ForEach @(
        @{ Case = 'two rows of the last day of the window are missing'; Until = '2026-10-20'; Short = 2 }
        @{ Case = 'nothing is missing'; Until = '2026-10-25'; Short = 0 }
    ) {
        $script:ReadLastDay = $true
        $script:ConsumptionWindow = Get-ConsumptionWindow -Now ([datetime]'2026-10-27T10:00:00')
        $script:FullPage = New-DatedUsagePage -Count 1000 -FirstDay ([datetime]'2026-10-01') -LastDay ([datetime]$Until) -LastDayRows 40
        # What Azure holds for the last day of the window, read on its own.
        $script:NewestPage = if ($Short) { New-DatedUsagePage -Count $Short -FirstDay ([datetime]'2026-10-25') -LastDay ([datetime]'2026-10-25') -Group 'rg-more' } else { $script:FullPage }
        Mock Get-UsageAggregates {
            if ($ReportedStartTime -eq $script:ConsumptionWindow.Start) { return $script:FullPage }
            New-DayPage -Page $(if ($ReportedStartTime -eq [datetime]'2026-10-25') { $script:NewestPage } else { $script:FullPage }) -Day $ReportedStartTime
        }
        GetResorceConsumption
        $Global:ConsumptionRecordCount | Should -Be 1000
        $Failed = @($Global:ConsumptionFailedSubs | Where-Object { $null -ne $_ })
        $Failed.Count | Should -Be ([int]($Short -gt 0))
        if ($Short) { $Failed[0].Message | Should -BeLike 'Azure ended the usage pages early: the newest usage is missing, 2 usage row(s) for 2 resource and meter pair(s)*' }
        $script:Said = 'Consumption for Alpha: the last usage page was full and had no next-page marker; the check of the days from {0} to 2026-10-26 (1 page(s)) found no usage after {0}, the last usage day read, so the pull is complete.' -f $Until
        Should -Invoke Write-Log -Times ([int]($Short -eq 0)) -Exactly -ParameterFilter { $NoConsole -and $ToDebugLog -and $Message -ceq $script:Said }
        Should -Invoke Write-Log -Times ([int]($Short -eq 0)) -Exactly -ParameterFilter { $Message -match 'pull is complete' }
    }

    # Rows reported late, all of days before the window. The check then has other rows
    # of such days too: only the rows of the last usage day count, on both sides.
    It 'asks for the check from the window start when the last usage day read is before it, and counts only the rows of that day' {
        $script:ConsumptionWindow = Get-ConsumptionWindow -Now ([datetime]'2026-10-27T10:00:00')
        $script:FullPage = New-DatedUsagePage -Count 1000 -FirstDay ([datetime]'2026-09-20') -LastDay ([datetime]'2026-09-22') -LastDayRows 40
        $script:CheckPage = New-DatedUsagePage -Count 900 -FirstDay ([datetime]'2026-09-20') -LastDay ([datetime]'2026-09-22') -LastDayRows 40
        $script:Calls = 0
        Mock Get-UsageAggregates {
            $script:Calls++
            if ($script:Calls -eq 1) { return $script:FullPage }
            $script:CheckPage
        }
        GetResorceConsumption
        Should -Invoke Get-UsageAggregates -Times 2 -Exactly -ParameterFilter { $ReportedStartTime -eq $script:ConsumptionWindow.Start -and $ReportedEndTime -eq $script:ConsumptionWindow.End }
        @($Global:ConsumptionFailedSubs).Count | Should -Be 0
        Should -Invoke Write-Log -Times 1 -Exactly -ParameterFilter { $Message -ceq 'Consumption check: the pull read 40 row(s) of 2026-09-22, the last usage day read; the check read 40 row(s) of that day.' }
    }

    It 'under -ResourceGroup, checks on the rows Azure sent, not the rows kept' {
        $script:ConsumptionWindow = Get-ConsumptionWindow -Now ([datetime]'2026-10-27T10:00:00')
        $script:ResourceGroup = 'rg-one'
        # One row of rg-one; the other 999, the latest usage day among them, of rg-two.
        $script:FullPage = New-DatedUsagePage -Count 1000 -FirstDay ([datetime]'2026-10-01') -LastDay ([datetime]'2026-10-03') -Group 'rg-two'
        $script:FullPage.UsageAggregations[0].Properties.InstanceData = (@{ 'Microsoft.Resources' = @{ resourceUri = '/subscriptions/sub-a/resourceGroups/rg-one/providers/Microsoft.Network/networkSecurityGroups/nsg-kept'; location = 'westeurope' } } | ConvertTo-Json -Compress)
        $script:LaterPage = New-DatedUsagePage -Count 1 -FirstDay ([datetime]'2026-10-05') -LastDay ([datetime]'2026-10-05') -Group 'rg-two'
        Mock Get-UsageAggregates {
            if ($ReportedStartTime -eq $script:ConsumptionWindow.Start) { return $script:FullPage }
            $script:LaterPage
        }
        GetResorceConsumption
        @(Import-Csv -Path $Global:ConsumptionFileCsv).Count | Should -Be 1
        @($Global:ConsumptionFailedSubs).Count | Should -Be 1
        $Global:ConsumptionFailedSubs[0].Message | Should -Match 'but Azure has usage after 2026-10-03, the last usage day read'
        $Global:ConsumptionFailedSubs[0].Message | Should -Match 'stopped at consumption page 2, after 1 record\(s\)'
    }

    # The up-front check reads such a row as having no resource URI
    # (Get-ConsumptionRowResourceUri); the billing phase keeps its cost.
    It 'keeps a usage row whose InstanceData is <Case>, with blank resource fields, and collects the rest of the subscription' -ForEach @(
        @{ Case = 'missing'; Value = $null }
        @{ Case = 'empty'; Value = '' }
        @{ Case = 'not JSON'; Value = '{"Microsoft.Resources": {' }
        @{ Case = 'JSON without Microsoft.Resources'; Value = '{}' }
    ) {
        $script:ConsumptionWindow = Get-ConsumptionWindow -Now ([datetime]'2026-10-27T10:00:00')
        $script:BadInstance = $Value
        Mock Get-UsageAggregates {
            if ($ContinuationToken -eq 'page-2')
            {
                return [pscustomobject]@{ UsageAggregations = @(New-UsageRow -ResourceUri '/subscriptions/sub-a/resourceGroups/rg-one/providers/Microsoft.Network/networkSecurityGroups/nsg-3'); ContinuationToken = $null }
            }
            $Bad = New-UsageRow -ResourceUri 'placeholder' -Quantity 7.25
            $Bad.Properties.InstanceData = $script:BadInstance
            $Bad.Properties.MeterCategory = 'Support'
            [pscustomobject]@{ UsageAggregations = @((New-UsageRow -ResourceUri '/subscriptions/sub-a/resourceGroups/rg-one/providers/Microsoft.Network/networkSecurityGroups/nsg-1'), $Bad); ContinuationToken = 'page-2' }
        }
        GetResorceConsumption
        @($Global:ConsumptionFailedSubs).Count | Should -Be 0
        Should -Invoke Get-UsageAggregates -Times 2 -Exactly
        $Rows = @(Import-Csv -Path $Global:ConsumptionFileCsv)
        $Rows.Count | Should -Be 3
        $Global:ConsumptionRecordCount | Should -Be 3
        $Kept = @($Rows | Where-Object { $_.MeterCategory -eq 'Support' })
        $Kept.Count | Should -Be 1
        $Kept[0].Quantity | Should -Be '7.25'
        $Kept[0].ResourceId | Should -BeNullOrEmpty
        $Kept[0].ResourceLocation | Should -BeNullOrEmpty
        # Every field keeps the type it has in the other rows: blank text, not null.
        $Instance = $Kept[0].InstanceData | ConvertFrom-Json
        $Instance.'Microsoft.Resources'.ResourceUri | Should -BeExactly ''
        $Instance.'Microsoft.Resources'.Location | Should -BeExactly ''
        $Instance.'Microsoft.Resources'.additionalInfo.vCores | Should -Be 0
        $Instance.'Microsoft.Resources'.additionalInfo.ServiceType | Should -BeExactly ''
    }

    It 'does not say a -ResourceGroup run cannot filter consumption by resource group, since it does' {
        $script:ConsumptionWindow = Get-ConsumptionWindow -Now ([datetime]'2026-10-27T10:00:00')
        $script:ResourceGroup = 'rg-one'
        $Global:Subscriptions = @([pscustomobject]@{ Id = 'sub-a'; Name = 'Alpha' }, [pscustomobject]@{ Id = 'sub-b'; Name = 'Beta' })
        Mock Get-UsageAggregates { [pscustomobject]@{ UsageAggregations = @(New-UsageRow -ResourceUri '/subscriptions/sub-a/resourceGroups/rg-one/providers/Microsoft.Network/networkSecurityGroups/nsg-1'); ContinuationToken = $null } }
        GetResorceConsumption
        Should -Invoke Write-Log -Times 0 -ParameterFilter { $Message -match 'Cannot filter consumption' }
        @(Import-Csv -Path $Global:ConsumptionFileCsv).Count | Should -Be 1
    }

    # On an ICU host (Linux, macOS) the en-US time pattern has U+202F before
    # AM/PM, so the culture's default date text is not the same on every host.
    It 'writes UsageStartTime and UsageEndTime as M/d/yyyy h:mm:ss tt with a plain space, in ASCII' {
        $script:ConsumptionWindow = Get-ConsumptionWindow -Now ([datetime]'2026-10-27T10:00:00')
        Mock Get-UsageAggregates {
            $A = New-UsageRow -ResourceUri '/subscriptions/sub-a/resourceGroups/rg-one/providers/Microsoft.Network/networkSecurityGroups/nsg-1'
            $B = New-UsageRow -ResourceUri '/subscriptions/sub-a/resourceGroups/rg-one/providers/Microsoft.Network/networkSecurityGroups/nsg-2'
            $B.Properties.UsageStartTime = [datetime]'2026-10-01T13:05:09'
            $B.Properties.UsageEndTime = [datetime]'2026-12-31T23:59:59'
            [pscustomobject]@{ UsageAggregations = @($A, $B); ContinuationToken = $null }
        }
        GetResorceConsumption
        $Rows = @(Import-Csv -Path $Global:ConsumptionFileCsv)
        $Rows[0].UsageStartTime | Should -BeExactly '10/1/2026 12:00:00 AM'
        $Rows[0].UsageEndTime | Should -BeExactly '10/2/2026 12:00:00 AM'
        $Rows[1].UsageStartTime | Should -BeExactly '10/1/2026 1:05:09 PM'
        $Rows[1].UsageEndTime | Should -BeExactly '12/31/2026 11:59:59 PM'
        $Bytes = [System.IO.File]::ReadAllBytes($Global:ConsumptionFileCsv)
        @($Bytes | Where-Object { $_ -gt 127 }).Count | Should -Be 0 -Because 'the date text holds no U+202F or other non-ASCII character'
    }

    It 'writes the clock value of the date as it came, whatever its Kind' {
        $script:ConsumptionWindow = Get-ConsumptionWindow -Now ([datetime]'2026-10-27T10:00:00')
        Mock Get-UsageAggregates {
            $Rows = foreach ($Kind in @('Utc', 'Local', 'Unspecified'))
            {
                $Row = New-UsageRow -ResourceUri '/subscriptions/sub-a/resourceGroups/rg-one/providers/Microsoft.Network/networkSecurityGroups/nsg-1'
                $Row.Properties.UsageStartTime = [datetime]::SpecifyKind([datetime]'2026-10-05T00:00:00', $Kind)
                $Row
            }
            [pscustomobject]@{ UsageAggregations = @($Rows); ContinuationToken = $null }
        }
        GetResorceConsumption
        # Compared ordinally: a culture-aware comparison can treat U+202F as a space.
        $Text = (@(Import-Csv -Path $Global:ConsumptionFileCsv) | ForEach-Object { $_.UsageStartTime }) -join '|'
        [string]::Equals($Text, '10/5/2026 12:00:00 AM|10/5/2026 12:00:00 AM|10/5/2026 12:00:00 AM', [System.StringComparison]::Ordinal) | Should -BeTrue -Because "the text was '$Text'"
    }
}

Describe 'Test-ConsumptionRowsHavePositiveQuantity' {
    It 'is false for no rows, zero, negative and non-numeric quantities' {
        Test-ConsumptionRowsHavePositiveQuantity -Rows @() | Should -BeFalse
        Test-ConsumptionRowsHavePositiveQuantity -Rows @([pscustomobject]@{ Quantity = 0 }, [pscustomobject]@{ Quantity = [decimal]0 }) | Should -BeFalse
        Test-ConsumptionRowsHavePositiveQuantity -Rows @([pscustomobject]@{ Quantity = -1 }) | Should -BeFalse
        Test-ConsumptionRowsHavePositiveQuantity -Rows @([pscustomobject]@{ Quantity = 'n/a' }, [pscustomobject]@{ Quantity = $null }, [pscustomobject]@{ Quantity = $true }) | Should -BeFalse
    }

    It 'is true when any row has a quantity above zero' {
        Test-ConsumptionRowsHavePositiveQuantity -Rows @([pscustomobject]@{ Quantity = 0 }, [pscustomobject]@{ Quantity = [decimal]0.0001 }) | Should -BeTrue
        Test-ConsumptionRowsHavePositiveQuantity -Rows @([pscustomobject]@{ Quantity = '4.5' }) | Should -BeTrue
    }
}

Describe 'Invoke-ConsumptionValueProbe and Get-ConsumptionCheckVerdict' {
    BeforeEach {
        Mock Start-Sleep { }
        Mock Set-AzContext { [pscustomobject]@{ Subscription = [pscustomobject]@{ Id = $Subscription } } }
    }

    It 'refuses an empty result (no error, zero rows)' {
        Mock Get-UsageAggregatesPage { New-UsagePage }
        $Probe = Invoke-ConsumptionValueProbe -SubscriptionId 'sub-a' -Window $script:Window
        $Verdict = Get-ConsumptionCheckVerdict -Probe $Probe -ResourceCount 5
        $Verdict.Outcome | Should -Be 'NoRows'
        $Verdict.Passed | Should -BeFalse
    }

    It 'refuses when rows come back but every quantity is 0' {
        Mock Get-UsageAggregatesPage { New-UsagePage -Quantities @(0, 0, 0) }
        $Verdict = Get-ConsumptionCheckVerdict -Probe (Invoke-ConsumptionValueProbe -SubscriptionId 'sub-a' -Window $script:Window) -ResourceCount 5
        $Verdict.Outcome | Should -Be 'NoPositiveQuantity'
        $Verdict.Passed | Should -BeFalse
    }

    It 'passes on one positive row and queries the billing phase window with the same options' {
        Mock Get-UsageAggregatesPage { New-UsagePage -Quantities @(0, 2.5) }
        $Probe = Invoke-ConsumptionValueProbe -SubscriptionId 'sub-a' -Window $script:Window
        (Get-ConsumptionCheckVerdict -Probe $Probe -ResourceCount 5).Outcome | Should -Be 'Pass'
        Should -Invoke Get-UsageAggregatesPage -Times 1 -Exactly -ParameterFilter {
            $ReportedStartTime -eq $script:Window.Start -and $ReportedEndTime -eq $script:Window.End -and
            $AggregationGranularity -eq 'Daily' -and $ShowDetails -eq $true
        }
        Should -Invoke Get-UsageAggregatesPage -Times 1 -Exactly -ParameterFilter { $SubscriptionId -eq 'sub-a' }
    }

    It 'passes when the only positive row is on page 2, and stops paging there' {
        Mock Get-UsageAggregatesPage { New-UsagePage -Quantities @(0, 0) -Token 'page2' } -ParameterFilter { [string]::IsNullOrEmpty($ContinuationToken) }
        Mock Get-UsageAggregatesPage { New-UsagePage -Quantities @(0, 7) -Token 'page3' } -ParameterFilter { $ContinuationToken -eq 'page2' }
        Mock Get-UsageAggregatesPage { New-UsagePage -Quantities @(9) } -ParameterFilter { $ContinuationToken -eq 'page3' }
        $Probe = Invoke-ConsumptionValueProbe -SubscriptionId 'sub-a' -Window $script:Window
        (Get-ConsumptionCheckVerdict -Probe $Probe -ResourceCount 5).Outcome | Should -Be 'Pass'
        $Probe.PagesRead | Should -Be 2
        Should -Invoke Get-UsageAggregatesPage -Times 0 -Exactly -ParameterFilter { $ContinuationToken -eq 'page3' }
    }

    It 'refuses a permission error without retrying it' {
        Mock Get-UsageAggregatesPage { throw (New-StatusException -Message "The client does not have authorization to perform action 'Microsoft.Commerce/UsageAggregates/read'" -Status Forbidden) }
        $Probe = Invoke-ConsumptionValueProbe -SubscriptionId 'sub-a' -Window $script:Window
        $Verdict = Get-ConsumptionCheckVerdict -Probe $Probe -ResourceCount 5
        $Verdict.Outcome | Should -Be 'Denied'
        $Verdict.Passed | Should -BeFalse
        Should -Invoke Get-UsageAggregatesPage -Times 1 -Exactly
    }

    It 'reads the refusal of a proxy as an error, not as a missing right, whatever its address holds: <Address>' -ForEach @(
        @{ Address = 'http://proxy.example.test:403/' }
        @{ Address = 'http://authorize.example.test:8080/' }
        @{ Address = 'http://forbidden:made-pass@proxy.example.test:8080/' }
    ) {
        $Refusal = [System.Net.Http.HttpRequestException]::new(("The proxy tunnel request to proxy '{0}' failed with status code '407'." -f $Address))
        $Probe = [pscustomobject]@{ PositiveFound = $false; RowsSeen = 0; PagesRead = 0; PageCapReached = $false; Attempts = 1; Error = $Refusal }
        $Verdict = Get-ConsumptionCheckVerdict -Probe $Probe -ResourceCount 5
        $Verdict.Outcome | Should -Be 'Error'
        $Verdict.Passed | Should -BeFalse
    }

    It 'passes when a transient failure is followed by success' {
        $script:Calls = 0
        Mock Get-UsageAggregatesPage {
            $script:Calls++
            if ($script:Calls -le 2) { throw (New-StatusException -Message 'Too many requests' -Status TooManyRequests) }
            New-UsagePage -Quantities @(1)
        }
        $Probe = Invoke-ConsumptionValueProbe -SubscriptionId 'sub-a' -Window $script:Window
        (Get-ConsumptionCheckVerdict -Probe $Probe -ResourceCount 5).Outcome | Should -Be 'Pass'
        Should -Invoke Get-UsageAggregatesPage -Times 3 -Exactly
        Should -Invoke Start-Sleep -Times 2 -Exactly
    }

    It 'passes when an error it does not recognise is followed by success' {
        $script:Calls = 0
        Mock Get-UsageAggregatesPage {
            $script:Calls++
            if ($script:Calls -eq 1) { throw ([System.Net.Http.HttpRequestException]::new('An error occurred while sending the request.')) }
            New-UsagePage -Quantities @(1)
        }
        $Probe = Invoke-ConsumptionValueProbe -SubscriptionId 'sub-a' -Window $script:Window
        (Get-ConsumptionCheckVerdict -Probe $Probe -ResourceCount 5).Outcome | Should -Be 'Pass'
        $Probe.Attempts | Should -Be 2
        Should -Invoke Get-UsageAggregatesPage -Times 2 -Exactly
        Should -Invoke Start-Sleep -Times 1 -Exactly -ParameterFilter { $Seconds -eq 2 }
    }

    It 'refuses an access-denied error that has no status code without retrying it' {
        Mock Get-UsageAggregatesPage { throw ([System.Net.Http.HttpRequestException]::new('Access denied.')) }
        $Probe = Invoke-ConsumptionValueProbe -SubscriptionId 'sub-a' -Window $script:Window
        (Get-ConsumptionCheckVerdict -Probe $Probe -ResourceCount 5).Passed | Should -BeFalse
        $Probe.Attempts | Should -Be 1
        Should -Invoke Get-UsageAggregatesPage -Times 1 -Exactly
        Should -Invoke Start-Sleep -Times 0 -Exactly
    }

    It 'refuses a transient failure that persists after the bounded retries' {
        Mock Get-UsageAggregatesPage { throw (New-StatusException -Message 'Service unavailable' -Status ServiceUnavailable) }
        $Probe = Invoke-ConsumptionValueProbe -SubscriptionId 'sub-a' -Window $script:Window -MaxRetries 3
        $Verdict = Get-ConsumptionCheckVerdict -Probe $Probe -ResourceCount 5
        $Verdict.Outcome | Should -Be 'Error'
        $Verdict.Passed | Should -BeFalse
        Should -Invoke Get-UsageAggregatesPage -Times 4 -Exactly
    }

    It 'refuses a 400 without retrying it' {
        Mock Get-UsageAggregatesPage { throw (New-CloudShapedException -Message 'InvalidInput: The reportedstarttime must have the time set to midnight (0:00:00Z).' -Status BadRequest) }
        $Probe = Invoke-ConsumptionValueProbe -SubscriptionId 'sub-a' -Window $script:Window
        $Verdict = Get-ConsumptionCheckVerdict -Probe $Probe -ResourceCount 5
        $Verdict.Outcome | Should -Be 'Error'
        $Verdict.Detail | Should -Match 'HTTP 400'
        Should -Invoke Get-UsageAggregatesPage -Times 1 -Exactly
        Should -Invoke Start-Sleep -Times 0 -Exactly
    }

    It 'names the subscription in its usage request and does not switch the Azure context' {
        Mock Set-AzContext { throw 'no context switch expected' }
        Mock Get-UsageAggregatesPage { New-UsagePage -Quantities @(1) }
        $Verdict = Get-ConsumptionCheckVerdict -Probe (Invoke-ConsumptionValueProbe -SubscriptionId 'sub-a' -Window $script:Window) -ResourceCount 5
        $Verdict.Outcome | Should -Be 'Pass'
        Should -Invoke Get-UsageAggregatesPage -Times 1 -Exactly -ParameterFilter { $SubscriptionId -eq 'sub-a' }
        Should -Invoke Set-AzContext -Times 0 -Exactly
    }
}

Describe 'Get-UsageAggregatesPage (the usage API Get-UsageAggregates wraps)' {
    BeforeEach {
        Mock Start-Sleep { }
        $script:Paths = [System.Collections.Generic.List[string]]::new()
        $script:Answers = [System.Collections.Generic.Queue[object]]::new()
        Mock Invoke-AzRestMethod { $script:Paths.Add([string]$Path); $script:Answers.Dequeue() }
        function New-RestAnswer
        {
            param([int]$Status = 200, $Body = @{ value = @() }, [string]$Raw)
            $Content = if ($PSBoundParameters.ContainsKey('Raw')) { $Raw } else { $Body | ConvertTo-Json -Depth 10 -Compress }
            [pscustomobject]@{ StatusCode = $Status; Content = $Content }
        }
        $script:NextLink = 'https://management.azure.com/subscriptions/sub-a/providers/Microsoft.Commerce/UsageAggregates?api-version=2015-06-01-preview&reportedStartTime=2026-09-25T00%3a00%3a00Z&continuationToken=abc%2Bdef%3D'
    }

    It 'names the subscription in the path and sends the cmdlet''s window and options' {
        $script:Answers.Enqueue((New-RestAnswer -Body @{ value = @(@{ properties = @{ quantity = 2.5; instanceData = '{"Microsoft.Resources":{"resourceUri":"/subscriptions/sub-a/resourceGroups/rg-one/x"}}' } }) }))
        $Page = Get-UsageAggregatesPage -SubscriptionId 'sub-a' -ReportedStartTime $script:Window.Start -ReportedEndTime $script:Window.End -AggregationGranularity 'Daily' -ShowDetails
        $script:Paths[0] | Should -Be '/subscriptions/sub-a/providers/Microsoft.Commerce/UsageAggregates?api-version=2015-06-01-preview&reportedStartTime=2026-09-25T00%3A00%3A00Z&reportedEndTime=2026-10-25T00%3A00%3A00Z&aggregationGranularity=Daily&showDetails=true'
        @($Page.UsageAggregations).Count | Should -Be 1
        $Page.UsageAggregations[0].Properties.Quantity | Should -Be 2.5
        Get-ConsumptionRowResourceUri -InstanceData $Page.UsageAggregations[0].Properties.InstanceData | Should -Be '/subscriptions/sub-a/resourceGroups/rg-one/x'
        $Page.ContinuationToken | Should -BeNullOrEmpty
    }

    It 'takes the continuation token from nextLink and asks for the next page with it on the same path' {
        $script:Answers.Enqueue((New-RestAnswer -Body @{ value = @(@{ properties = @{ quantity = 0 } }); nextLink = $script:NextLink }))
        $script:Answers.Enqueue((New-RestAnswer -Body @{ value = @(@{ properties = @{ quantity = 3 } }) }))
        $Probe = Invoke-ConsumptionValueProbe -SubscriptionId 'sub-a' -Window $script:Window
        $Probe.PositiveFound | Should -BeTrue
        $Probe.PagesRead | Should -Be 2
        $script:Paths[1] | Should -Be ($script:Paths[0] + '&continuationToken=abc%2Bdef%3D')
    }

    It 'turns an answer outside 2xx into an error with its HTTP status and Azure''s message: <Status> -> <Outcome> after <Calls> call(s)' -TestCases @(
        @{ Status = 403; Outcome = 'Denied'; Calls = 1 }
        @{ Status = 400; Outcome = 'Error'; Calls = 1 }
        @{ Status = 429; Outcome = 'Error'; Calls = 4 }
        @{ Status = 503; Outcome = 'Error'; Calls = 4 }
    ) {
        param($Status, $Outcome, $Calls)
        1..4 | ForEach-Object { $script:Answers.Enqueue((New-RestAnswer -Status $Status -Body @{ error = @{ code = 'SomeCode'; message = 'Azure says no.' } })) }
        $Probe = Invoke-ConsumptionValueProbe -SubscriptionId 'sub-a' -Window $script:Window
        $Verdict = Get-ConsumptionCheckVerdict -Probe $Probe -ResourceCount 5
        $Verdict.Outcome | Should -Be $Outcome
        $Verdict.Passed | Should -BeFalse
        $Verdict.Detail | Should -Be ('query failed (HTTP {0}, {1} attempt(s)): SomeCode: Azure says no.' -f $Status, $Calls)
        $script:Paths.Count | Should -Be $Calls
    }

    It 'says which HTTP status came back when the error answer is not JSON' {
        $script:Answers.Enqueue((New-RestAnswer -Status 403 -Raw '<html>denied</html>'))
        $Verdict = Get-ConsumptionCheckVerdict -Probe (Invoke-ConsumptionValueProbe -SubscriptionId 'sub-a' -Window $script:Window) -ResourceCount 5
        $Verdict.Outcome | Should -Be 'Denied'
        $Verdict.Detail | Should -Be 'query failed (HTTP 403, 1 attempt(s)): the usage API answered HTTP 403'
    }

    It 'stops the subscription (Error) after the bounded retries on a malformed answer: <Case>' -TestCases @(
        @{ Case = 'a 200 that is not JSON'; Raw = '{"value": [' ; NextLink = $null }
        @{ Case = 'a nextLink that is not a URL'; Raw = $null; NextLink = 'not a url' }
        @{ Case = 'a nextLink without a continuationToken'; Raw = $null; NextLink = 'https://management.azure.com/subscriptions/sub-a/providers/Microsoft.Commerce/UsageAggregates?api-version=2015-06-01-preview' }
    ) {
        param($Case, $Raw, $NextLink)
        1..4 | ForEach-Object {
            $Answer = if ($Raw) { New-RestAnswer -Raw $Raw } else { New-RestAnswer -Body @{ value = @(@{ properties = @{ quantity = 0 } }); nextLink = $NextLink } }
            $script:Answers.Enqueue($Answer)
        }
        $Verdict = Get-ConsumptionCheckVerdict -Probe (Invoke-ConsumptionValueProbe -SubscriptionId 'sub-a' -Window $script:Window) -ResourceCount 5
        $Verdict.Outcome | Should -Be 'Error'
        $Verdict.Passed | Should -BeFalse
        $script:Paths.Count | Should -Be 4
        Should -Invoke Start-Sleep -Times 3 -Exactly
    }
}

Describe 'Usage probe page cap' {
    BeforeEach {
        Mock Start-Sleep { }
        Mock Set-AzContext { [pscustomobject]@{ Subscription = [pscustomobject]@{ Id = $Subscription } } }
        # Offers 60 pages of zero quantities, so a reader without a cap reads all
        # 60 and one with the default cap of 50 stops at 50.
        $script:PageCalls = 0
        Mock Get-UsageAggregatesPage {
            $script:PageCalls++
            $Next = if ($script:PageCalls -lt 60) { 'more' } else { $null }
            New-UsagePage -Quantities @(0) -Token $Next
        }
    }

    It 'stops after 50 pages by default and says only those pages were read' {
        $Probe = Invoke-ConsumptionValueProbe -SubscriptionId 'sub-a' -Window $script:Window
        $Probe.PagesRead | Should -Be 50
        $Probe.PageCapReached | Should -BeTrue
        Should -Invoke Get-UsageAggregatesPage -Times 50 -Exactly
        $Verdict = Get-ConsumptionCheckVerdict -Probe $Probe -ResourceCount 5
        $Verdict.Outcome | Should -Be 'NoPositiveQuantity'
        $Verdict.Passed | Should -BeFalse
        $Verdict.Detail | Should -Match 'only the first 50 page\(s\) were read'
    }

    It 'honours -MaxPages' {
        $Probe = Invoke-ConsumptionValueProbe -SubscriptionId 'sub-a' -Window $script:Window -MaxPages 3
        $Probe.PagesRead | Should -Be 3
        $Probe.PageCapReached | Should -BeTrue
        Should -Invoke Get-UsageAggregatesPage -Times 3 -Exactly
    }

    It 'is not reached when the last page is exactly the cap' {
        Mock Get-UsageAggregatesPage { New-UsagePage -Quantities @(0) -Token 'page2' } -ParameterFilter { [string]::IsNullOrEmpty($ContinuationToken) }
        Mock Get-UsageAggregatesPage { New-UsagePage -Quantities @(0) } -ParameterFilter { $ContinuationToken -eq 'page2' }
        $Probe = Invoke-ConsumptionValueProbe -SubscriptionId 'sub-a' -Window $script:Window -MaxPages 2
        $Probe.PagesRead | Should -Be 2
        $Probe.PageCapReached | Should -BeFalse
        (Get-ConsumptionCheckVerdict -Probe $Probe -ResourceCount 5).Detail | Should -Not -Match 'only the first'
    }

    It 'passes with a warning at the cap when both role-check answers confirm the usage permission' {
        $Probe = Invoke-ConsumptionValueProbe -SubscriptionId 'sub-a' -Window $script:Window -MaxPages 3
        $Role = [pscustomobject]@{ Id = 'sub-a'; UsageVerdict = 'Yes'; Assignments = [pscustomobject]@{ UsageGrantedBy = @('Reader at subscription') } }
        $Verdict = Get-ConsumptionCheckVerdict -Probe $Probe -ResourceCount 5 -UsageRole $Role
        $Verdict.Outcome | Should -Be 'NoUsage'
        $Verdict.Passed | Should -BeTrue
        $Verdict.Detail | Should -Match 'only the first 3 page\(s\) were read'
    }

    Context 'what the run says when the cap was reached' {
        BeforeEach {
            $script:Printed = [System.Collections.Generic.List[string]]::new()
            Mock Write-Host { $script:Printed.Add([string]$Object) }
            Mock Get-AzContext { $null }
            Mock Invoke-AzRestMethod { New-ResourceCountResponse -Counts @{ 'sub-a' = 3 } }
            $script:SubAlpha = @([pscustomobject]@{ Id = 'sub-a'; Name = 'Alpha' })
            $script:Confirmed = @([pscustomobject]@{ Id = 'sub-a'; UsageVerdict = 'Yes'; Assignments = [pscustomobject]@{ UsageGrantedBy = @('Reader at subscription') } })
        }

        It 'with the usage permission confirmed, says only the first 50 pages had no usage above zero, never that the sheet is empty' {
            $Result = Invoke-ConsumptionDataCheck -Subscriptions $script:SubAlpha -Window $script:Window -RoleCheck $script:Confirmed
            $Result.ShouldBlock | Should -BeFalse
            $Result.NoUsage[0].PageCapReached | Should -BeTrue
            Write-ConsumptionDataCheckReport -Result $Result
            Write-NoUsageSummary -ConsumptionResult $Result
            $Text = $script:Printed -join "`n"
            $Text | Should -Match 'WARNING: no usage above zero in the first 50 page\(s\) read for 2026-09-25 to 2026-10-25; later pages were not checked\. The run continues and the consumption phase reads every page\.'
            $Text | Should -Match '1 subscription\(s\) showed no usage above zero in the first 50 page\(s\) read for 2026-09-25 to 2026-10-25 and continue'
            $Text | Should -Match 'Subscriptions with no usage above zero in the first 50 page\(s\) the check read: 1'
            $Text | Should -Not -Match 'sheet (will be|is) empty|empty consumption sheet'
            $Text | Should -Not -Match 'Typical causes'
        }

        It 'on a stop, says the subscription had no usage above zero in the pages read' {
            $Result = Invoke-ConsumptionDataCheck -Subscriptions $script:SubAlpha -Window $script:Window
            $Result.ShouldBlock | Should -BeTrue
            $script:Printed.Clear()
            Write-ConsumptionDataCheckReport -Result $Result
            $Text = $script:Printed -join "`n"
            $Text | Should -Match '1 of 1 checked subscription\(s\) returned no usage values for 2026-09-25 to 2026-10-25 \(1 of them: none above zero in the first 50 page\(s\) read; later pages were not checked\)\.'
            $Text | Should -Match 'Alpha \(sub-a\): NoPositiveQuantity - 50 usage row\(s\) came back, none with a quantity above zero; only the first 50 page\(s\) were read'
            $Text | Should -Not -Match 'sheet (will be|is) empty'
        }
    }
}

Describe 'Resource group runs (-ResourceGroup)' {
    BeforeAll {
        function New-RgUsagePage
        {
            param([object[]]$Rows, [string]$Token = $null)
            [pscustomobject]@{
                UsageAggregations = @($Rows | ForEach-Object {
                        $Instance = if ($null -eq $_.Uri) { $_.Raw } else { @{ 'Microsoft.Resources' = @{ resourceUri = $_.Uri } } | ConvertTo-Json -Compress }
                        [pscustomobject]@{ Properties = [pscustomobject]@{ Quantity = $_.Quantity; InstanceData = $Instance } }
                    })
                ContinuationToken = $Token
            }
        }
        $script:InRg = '/subscriptions/sub-a/resourceGroups/RG-One/providers/Microsoft.CognitiveServices/accounts/acct-1'
        $script:OtherRg = '/subscriptions/sub-a/resourceGroups/rg-two/providers/Microsoft.CognitiveServices/accounts/acct-2'
    }

    BeforeEach {
        Mock Start-Sleep { }
        Mock Set-AzContext { [pscustomobject]@{ Subscription = [pscustomobject]@{ Id = $Subscription } } }
    }

    It 'matches a resource URI to the resource group without case, by its /<name>/ segment' {
        Test-ConsumptionResourceUriInResourceGroup -ResourceUri $script:InRg -ResourceGroup 'rg-one' | Should -BeTrue
        Test-ConsumptionResourceUriInResourceGroup -ResourceUri $script:InRg.ToUpperInvariant() -ResourceGroup 'Rg-One' | Should -BeTrue
        Test-ConsumptionResourceUriInResourceGroup -ResourceUri $script:OtherRg -ResourceGroup 'rg-one' | Should -BeFalse
        Test-ConsumptionResourceUriInResourceGroup -ResourceUri '/subscriptions/sub-a/resourceGroups/rg-one-b/providers/x/y/z' -ResourceGroup 'rg-one' | Should -BeFalse
        Test-ConsumptionResourceUriInResourceGroup -ResourceUri $null -ResourceGroup 'rg-one' | Should -BeFalse
        Test-ConsumptionResourceUriInResourceGroup -ResourceUri $script:InRg -ResourceGroup '' | Should -BeFalse
    }

    It 'does not match a resource or provider of another resource group whose name equals the resource group (<Case>)' -TestCases @(
        @{ Case = 'web app slot named like the resource group'; Uri = '/subscriptions/sub-a/resourceGroups/prod/providers/Microsoft.Web/sites/web/slots/staging'; Rg = 'web' }
        @{ Case = 'SQL server named like the resource group'; Uri = '/subscriptions/sub-a/resourceGroups/prod/providers/Microsoft.Sql/servers/web/databases/db1'; Rg = 'web' }
        @{ Case = 'provider namespace equal to the resource group'; Uri = '/subscriptions/sub-a/resourceGroups/prod/providers/Microsoft.Web/sites/app1'; Rg = 'microsoft.web' }
        @{ Case = 'not a resource URI'; Uri = 'resourceGroups/web/providers/Microsoft.Web/sites/app1'; Rg = 'web' }
        @{ Case = 'resource group segment missing'; Uri = '/subscriptions/sub-a/providers/Microsoft.Web/sites/web/x'; Rg = 'web' }
    ) {
        param($Case, $Uri, $Rg)
        Test-ConsumptionResourceUriInResourceGroup -ResourceUri $Uri -ResourceGroup $Rg | Should -BeFalse
    }

    It 'matches the resource group''s own resources and the resource group itself' {
        Test-ConsumptionResourceUriInResourceGroup -ResourceUri '/subscriptions/sub-a/resourceGroups/web/providers/Microsoft.Web/sites/app1' -ResourceGroup 'web' | Should -BeTrue
        Test-ConsumptionResourceUriInResourceGroup -ResourceUri '/subscriptions/sub-a/resourcegroups/WEB' -ResourceGroup 'web' | Should -BeTrue
    }

    It 'reads the resource URI from InstanceData, and nothing from missing or malformed InstanceData (<Case>)' -TestCases @(
        @{ Case = 'missing'; Raw = $null }
        @{ Case = 'empty'; Raw = '' }
        @{ Case = 'not JSON'; Raw = '{"Microsoft.Resources": {"resourceUri": ' }
        @{ Case = 'a JSON string'; Raw = '"/subscriptions/sub-a/resourceGroups/rg-one/x"' }
        @{ Case = 'no URI'; Raw = '{"Microsoft.Resources": {"location": "westeurope"}}' }
        @{ Case = 'URI not a string'; Raw = '{"Microsoft.Resources": {"resourceUri": 5}}' }
    ) {
        param($Case, $Raw)
        Get-ConsumptionRowResourceUri -InstanceData $Raw | Should -BeNullOrEmpty
        Get-ConsumptionRowResourceUri -InstanceData (@{ 'Microsoft.Resources' = @{ resourceUri = $script:InRg } } | ConvertTo-Json -Compress) | Should -Be $script:InRg
    }

    It 'reads nothing, without an error, from InstanceData that lacks the URI under Set-StrictMode (<Case>)' -TestCases @(
        @{ Case = 'empty object'; Raw = '{}' }
        @{ Case = 'no URI property'; Raw = '{"Microsoft.Resources": {}}' }
        @{ Case = 'a JSON number'; Raw = '5' }
        @{ Case = 'a JSON array'; Raw = '[]' }
        @{ Case = 'resources not an object'; Raw = '{"Microsoft.Resources": "x"}' }
    ) {
        # A caller's shell can run with strict mode on, which a missing property read stops on.
        & {
            Set-StrictMode -Version Latest
            Get-ConsumptionRowResourceUri -InstanceData $Raw | Should -BeNullOrEmpty
        }
    }

    It 'does not pass on usage rows of other resource groups' {
        Mock Get-UsageAggregatesPage { New-RgUsagePage -Rows @(@{ Uri = $script:OtherRg; Quantity = 5 }, @{ Uri = $null; Raw = 'not json'; Quantity = 7 }) }
        $Probe = Invoke-ConsumptionValueProbe -SubscriptionId 'sub-a' -Window $script:Window -ResourceGroup 'rg-one'
        $Probe.PositiveFound | Should -BeFalse
        $Probe.RowsSeen | Should -Be 0
        $Verdict = Get-ConsumptionCheckVerdict -Probe $Probe -ResourceCount 2 -ResourceGroup 'rg-one'
        $Verdict.Outcome | Should -Be 'NoRows'
        $Verdict.Passed | Should -BeFalse
        $Verdict.Detail | Should -Be "the query succeeded but returned no usage rows for resource group 'rg-one'"
    }

    It 'passes on a positive usage row of the resource group, matched without case, on a later page' {
        Mock Get-UsageAggregatesPage { New-RgUsagePage -Rows @(@{ Uri = $script:OtherRg; Quantity = 5 }, @{ Uri = $script:InRg; Quantity = 0 }) -Token 'page2' } -ParameterFilter { [string]::IsNullOrEmpty($ContinuationToken) }
        Mock Get-UsageAggregatesPage { New-RgUsagePage -Rows @(@{ Uri = $script:InRg.ToLowerInvariant(); Quantity = 1.5 }) } -ParameterFilter { $ContinuationToken -eq 'page2' }
        $Probe = Invoke-ConsumptionValueProbe -SubscriptionId 'sub-a' -Window $script:Window -ResourceGroup 'RG-ONE'
        $Probe.PositiveFound | Should -BeTrue
        $Probe.PagesRead | Should -Be 2
        $Verdict = Get-ConsumptionCheckVerdict -Probe $Probe -ResourceCount 2 -ResourceGroup 'RG-ONE'
        $Verdict.Outcome | Should -Be 'Pass'
        $Verdict.Detail | Should -Be "usage values found for resource group 'RG-ONE' (2 row(s) read over 2 page(s): the check stops at its first page with usage; the consumption phase reads every page)"
    }

    It 'counts the resource group''s resources only, and exempts it when Resource Graph has none there' {
        $script:Payloads = [System.Collections.Generic.List[string]]::new()
        Mock Invoke-AzRestMethod { $script:Payloads.Add([string]$Payload); New-ResourceCountResponse -Counts @{} }
        Mock Get-AzContext { $null }
        Mock Write-Host { }
        Mock Get-UsageAggregatesPage { New-RgUsagePage -Rows @() }
        $Result = Invoke-ConsumptionDataCheck -Subscriptions @([pscustomobject]@{ Id = 'sub-a'; Name = 'Alpha' }) -Window $script:Window -ResourceGroup 'RG-One'
        ($script:Payloads[0] | ConvertFrom-Json).query | Should -Be "resources | where resourceGroup == 'rg-one' | summarize ResourceCount = count() by subscriptionId"
        $Result.Results[0].Outcome | Should -Be 'Exempt'
        $Result.Results[0].Detail | Should -Be "no resources in resource group 'RG-One' in Resource Graph; not checked (no usage to read)"
        $Result.ShouldBlock | Should -BeFalse
        Should -Invoke Get-UsageAggregatesPage -Times 0 -Exactly
    }

    It 'does not exempt anything for a resource group name that is not valid, and does not put it in a query' {
        Mock Invoke-AzRestMethod { throw 'no query expected' }
        $Counts = Get-SubscriptionResourceCounts -SubscriptionIds @('sub-a') -ResourceGroup "rg' or 1==1 //"
        $Counts.Count | Should -Be 0
        Should -Invoke Invoke-AzRestMethod -Times 0 -Exactly
    }

    It 'with the usage permission confirmed, passes a resource group with no usage with a warning that names it' {
        $script:Printed = [System.Collections.Generic.List[string]]::new()
        Mock Write-Host { $script:Printed.Add([string]$Object) }
        Mock Get-AzContext { $null }
        Mock Invoke-AzRestMethod { New-ResourceCountResponse -Counts @{ 'sub-a' = 1 } }
        Mock Get-UsageAggregatesPage { New-RgUsagePage -Rows @(@{ Uri = $script:OtherRg; Quantity = 5 }) }
        $Role = @([pscustomobject]@{ Id = 'sub-a'; UsageVerdict = 'Yes'; Assignments = [pscustomobject]@{ UsageGrantedBy = @('Reader at subscription') } })
        $Result = Invoke-ConsumptionDataCheck -Subscriptions @([pscustomobject]@{ Id = 'sub-a'; Name = 'Alpha' }) -Window $script:Window -ResourceGroup 'rg-one' -RoleCheck $Role
        $Result.ShouldBlock | Should -BeFalse
        $Result.ResourceGroup | Should -Be 'rg-one'
        Write-ConsumptionDataCheckReport -Result $Result
        Write-NoUsageSummary -ConsumptionResult $Result
        $Text = $script:Printed -join "`n"
        $Text | Should -Match "Verifying consumption data \(usage values for 2026-09-25 to 2026-10-25\) for resource group 'rg-one' in 1 subscription\(s\)\.\.\."
        $Text | Should -Match "WARNING: no usage above zero in resource group 'rg-one' for 2026-09-25 to 2026-10-25\."
        $Text | Should -Match "the consumption sheet for resource group 'rg-one' will be empty"
        $Text | Should -Match "1 subscription\(s\) returned no usage values for resource group 'rg-one' for 2026-09-25 to 2026-10-25 and continue"
        $Text | Should -Match "Subscriptions with no usage values for resource group 'rg-one': 1"
        $Text | Should -Match 'Typical causes: new resources, only free resources, or paused resources\. If usage was expected'
    }

    It 'without a confirmed usage permission, stops a resource group with usage only elsewhere' {
        $script:Printed = [System.Collections.Generic.List[string]]::new()
        Mock Write-Host { $script:Printed.Add([string]$Object) }
        Mock Get-AzContext { $null }
        Mock Invoke-AzRestMethod { New-ResourceCountResponse -Counts @{ 'sub-a' = 1 } }
        Mock Get-UsageAggregatesPage { New-RgUsagePage -Rows @(@{ Uri = $script:OtherRg; Quantity = 5 }) }
        $Result = Invoke-ConsumptionDataCheck -Subscriptions @([pscustomobject]@{ Id = 'sub-a'; Name = 'Alpha' }) -Window $script:Window -ResourceGroup 'rg-one'
        $Result.ShouldBlock | Should -BeTrue
        Write-ConsumptionDataCheckReport -Result $Result
        ($script:Printed -join "`n") | Should -Match "1 of 1 checked subscription\(s\) returned no usage values for resource group 'rg-one' for 2026-09-25 to 2026-10-25\."
    }
}

Describe 'Zero usage with the usage permission confirmed by the role check' {
    BeforeAll {
        # A role check record as Test-SubscriptionRoleAccessAll returns it; the
        # usage verdict comes from the real combination of the two answers.
        function New-RoleRecord
        {
            param([string]$Id = 'sub-a', [string]$Assignments, [string]$Permissions, [string[]]$GrantedBy = @())
            [pscustomobject]@{
                Id           = $Id
                State        = 'Readable'
                UsageVerdict = (Resolve-RoleCheckVerdict -Assignments $Assignments -Permissions $Permissions)
                Assignments  = [pscustomobject]@{ Usage = $Assignments; UsageGrantedBy = $GrantedBy }
            }
        }
        $script:NoRowsProbe = [pscustomobject]@{ PositiveFound = $false; RowsSeen = 0; PagesRead = 1; PageCapReached = $false; Attempts = 1; Error = $null }
        $script:ZeroProbe = [pscustomobject]@{ PositiveFound = $false; RowsSeen = 4; PagesRead = 1; PageCapReached = $false; Attempts = 1; Error = $null }
        $script:Confirmed = New-RoleRecord -Assignments 'Yes' -Permissions 'Yes' -GrantedBy @('Reader at subscription')
    }

    It 'passes NoRows as NoUsage, naming the role and scope, when both answers grant the permission' {
        $Verdict = Get-ConsumptionCheckVerdict -Probe $script:NoRowsProbe -ResourceCount 1 -UsageRole $script:Confirmed
        $Verdict.Outcome | Should -Be 'NoUsage'
        $Verdict.Passed | Should -BeTrue
        $Verdict.Detail | Should -Match 'returned no usage rows'
        $Verdict.Detail | Should -Match 'confirmed by the role assignments and by Azure \(Reader at subscription\)'
    }

    It 'passes NoPositiveQuantity as NoUsage when both answers grant the permission' {
        $Verdict = Get-ConsumptionCheckVerdict -Probe $script:ZeroProbe -ResourceCount 1 -UsageRole $script:Confirmed
        $Verdict.Outcome | Should -Be 'NoUsage'
        $Verdict.Passed | Should -BeTrue
        $Verdict.Detail | Should -Match '4 usage row\(s\) came back, none with a quantity above zero'
    }

    It 'still stops (<Expected>) when role assignments say <A> and Azure says <B>' -TestCases @(
        @{ A = 'Yes'; B = 'No'; Expected = 'NoRows' }
        @{ A = 'No'; B = 'Yes'; Expected = 'NoRows' }
        @{ A = 'NotVisible'; B = 'Yes'; Expected = 'NoRows' }
        @{ A = 'NotVisible'; B = 'No'; Expected = 'NoRows' }
        @{ A = 'No'; B = 'No'; Expected = 'NoRows' }
        @{ A = 'Unknown'; B = 'Yes'; Expected = 'NoRows' }
        @{ A = 'Yes'; B = 'Unknown'; Expected = 'NoRows' }
    ) {
        param($A, $B, $Expected)
        $Role = New-RoleRecord -Assignments $A -Permissions $B -GrantedBy @('Reader at subscription')
        $Verdict = Get-ConsumptionCheckVerdict -Probe $script:NoRowsProbe -ResourceCount 1 -UsageRole $Role
        $Verdict.Outcome | Should -Be $Expected
        $Verdict.Passed | Should -BeFalse
        (Get-ConsumptionCheckVerdict -Probe $script:ZeroProbe -ResourceCount 1 -UsageRole $Role).Outcome | Should -Be 'NoPositiveQuantity'
    }

    It 'still stops when there is no role check record for the subscription' {
        (Get-ConsumptionCheckVerdict -Probe $script:NoRowsProbe -ResourceCount 1 -UsageRole $null).Passed | Should -BeFalse
        (Get-ConsumptionCheckVerdict -Probe $script:NoRowsProbe -ResourceCount 1).Outcome | Should -Be 'NoRows'
    }

    It 'still stops on Denied and Error even when both answers grant the permission' {
        $Denied = [pscustomobject]@{ PositiveFound = $false; RowsSeen = 0; PagesRead = 0; Attempts = 1; Error = (New-StatusException -Message 'Forbidden' -Status Forbidden) }
        $Failure = [pscustomobject]@{ PositiveFound = $false; RowsSeen = 0; PagesRead = 0; Attempts = 4; Error = (New-StatusException -Message 'Service unavailable' -Status ServiceUnavailable) }
        $D = Get-ConsumptionCheckVerdict -Probe $Denied -ResourceCount 1 -UsageRole $script:Confirmed
        $E = Get-ConsumptionCheckVerdict -Probe $Failure -ResourceCount 1 -UsageRole $script:Confirmed
        $D.Outcome | Should -Be 'Denied'
        $D.Passed | Should -BeFalse
        $E.Outcome | Should -Be 'Error'
        $E.Passed | Should -BeFalse
    }

    It 'leaves Pass and Exempt unchanged' {
        $Positive = [pscustomobject]@{ PositiveFound = $true; RowsSeen = 2; PagesRead = 1; Attempts = 1; Error = $null }
        (Get-ConsumptionCheckVerdict -Probe $Positive -ResourceCount 1 -UsageRole $script:Confirmed).Outcome | Should -Be 'Pass'
        (Get-ConsumptionCheckVerdict -Probe $null -ResourceCount 0 -UsageRole $script:Confirmed).Outcome | Should -Be 'Exempt'
    }

    Context 'across subscriptions' {
        BeforeEach {
            Mock Start-Sleep { }
            $script:Printed = [System.Collections.Generic.List[object]]::new()
            Mock Write-Host { $script:Printed.Add([pscustomobject]@{ Text = [string]$Object; Colour = [string]$ForegroundColor }) }
            Mock Get-AzContext { $null }
            Mock Set-AzContext { [pscustomobject]@{ Subscription = [pscustomobject]@{ Id = $Subscription } } }
            Mock Invoke-AzRestMethod { New-ResourceCountResponse -Counts @{ 'sub-a' = 3; 'sub-b' = 1; 'sub-c' = 2 } }
            $script:Subs = @(
                [pscustomobject]@{ Id = 'sub-a'; Name = 'Alpha' }
                [pscustomobject]@{ Id = 'sub-b'; Name = 'Bravo' }
                [pscustomobject]@{ Id = 'sub-c'; Name = 'Charlie' }
            )
            # Alpha has usage; Bravo and Charlie return none. Bravo's usage
            # permission is confirmed by both answers, Charlie's only by Azure.
            Mock Get-UsageAggregatesPage { if ($SubscriptionId -eq 'sub-a') { New-UsagePage -Quantities @(2) } else { New-UsagePage } }
            $script:Roles = @(
                (New-RoleRecord -Id 'sub-a' -Assignments 'Yes' -Permissions 'Yes' -GrantedBy @('Reader at subscription'))
                (New-RoleRecord -Id 'sub-b' -Assignments 'Yes' -Permissions 'Yes' -GrantedBy @('Billing Reader at management group'))
                (New-RoleRecord -Id 'sub-c' -Assignments 'NotVisible' -Permissions 'Yes')
            )
        }

        It 'passes the confirmed subscription with a yellow warning and stops on the other one' {
            $Result = Invoke-ConsumptionDataCheck -Subscriptions $script:Subs -Window $script:Window -RoleCheck $script:Roles
            $Result.ShouldBlock | Should -BeTrue
            @($Result.Failed | ForEach-Object { $_.Id }) | Should -Be @('sub-c')
            @($Result.NoUsage | ForEach-Object { $_.Id }) | Should -Be @('sub-b')
            $Line = @($script:Printed | Where-Object { $_.Text -like '  `[NoUsage`] Bravo*' })
            $Line.Count | Should -Be 1
            $Line[0].Colour | Should -Be 'Yellow'
            $Line[0].Text | Should -Match 'Billing Reader at management group'
            $Warning = @($script:Printed | Where-Object { $_.Text -match 'WARNING: no usage above zero for 2026-09-25 to 2026-10-25' })
            $Warning.Count | Should -Be 1
            $Warning[0].Colour | Should -Be 'Yellow'
            $Warning[0].Text | Should -Match 'a new subscription, only free resources, or paused resources'
            $Warning[0].Text | Should -Match 'consumption sheet will be empty'

            $script:Printed.Clear()
            Write-ConsumptionDataCheckReport -Result $Result
            $Text = @($script:Printed | ForEach-Object { $_.Text }) -join "`n"
            $Text | Should -Match 'Charlie \(sub-c\): NoRows'
            $Text | Should -Not -Match 'Bravo \(sub-b\): '
            $Text | Should -Match '1 other subscription\(s\) returned no usage values too'
            $Text | Should -Match 'Cost Management Reader does NOT'
        }

        It 'continues when every subscription without usage is confirmed by both answers' {
            $script:Roles[2] = New-RoleRecord -Id 'sub-c' -Assignments 'Yes' -Permissions 'Yes' -GrantedBy @('Owner at subscription through a group')
            $Result = Invoke-ConsumptionDataCheck -Subscriptions $script:Subs -Window $script:Window -RoleCheck $script:Roles
            $Result.ShouldBlock | Should -BeFalse
            @($Result.NoUsage | ForEach-Object { $_.Id }) | Should -Be @('sub-b', 'sub-c')

            $script:Printed.Clear()
            Write-ConsumptionDataCheckReport -Result $Result
            $Lines = @($script:Printed | ForEach-Object { $_.Text })
            $Lines | Should -Contain 'Consumption data confirmed: 1 subscription(s) returned usage values for 2026-09-25 to 2026-10-25.'
            ($Lines -join "`n") | Should -Match '2 subscription\(s\) returned no usage values for 2026-09-25 to 2026-10-25 and continue with an empty consumption sheet'
        }

        It 'stops as before when no role check records are passed' {
            $Result = Invoke-ConsumptionDataCheck -Subscriptions $script:Subs -Window $script:Window
            @($Result.Failed | ForEach-Object { $_.Id }) | Should -Be @('sub-b', 'sub-c')
            @($Result.NoUsage).Count | Should -Be 0
        }
    }
}

Describe 'Write-NoUsageSummary (end-of-run list)' {
    BeforeEach {
        $script:Printed = [System.Collections.Generic.List[object]]::new()
        Mock Write-Host { $script:Printed.Add([pscustomobject]@{ Text = [string]$Object; Colour = [string]$ForegroundColor }) }
    }

    It 'lists every NoUsage subscription by name and id, in yellow' {
        $Result = Resolve-ConsumptionDataCheck -Window $script:Window -Results @(
            [pscustomobject]@{ Id = 'sub-a'; Name = 'Alpha'; Outcome = 'Pass'; Passed = $true }
            [pscustomobject]@{ Id = 'sub-b'; Name = 'Bravo'; Outcome = 'NoUsage'; Passed = $true }
            [pscustomobject]@{ Id = 'sub-c'; Name = 'Charlie'; Outcome = 'Exempt'; Passed = $true }
            [pscustomobject]@{ Id = 'sub-d'; Name = 'Delta'; Outcome = 'NoUsage'; Passed = $true }
        )
        Write-NoUsageSummary -ConsumptionResult $Result
        $Lines = @($script:Printed | Where-Object { $_.Text -ne '' })
        $Lines[0].Text | Should -Be 'Subscriptions with no usage values: 2 - the usage permission was confirmed, but no usage above zero came back for 2026-09-25 to 2026-10-25, so their consumption sheet is empty:'
        @($Lines | ForEach-Object { $_.Text }) | Should -Contain '  - Bravo (sub-b)'
        @($Lines | ForEach-Object { $_.Text }) | Should -Contain '  - Delta (sub-d)'
        @($Lines | ForEach-Object { $_.Text }) | Should -Not -Contain '  - Alpha (sub-a)'
        @($Lines | Where-Object { $_.Colour -ne 'Yellow' }).Count | Should -Be 0
    }

    It 'prints nothing when there are none, or when the check did not run' {
        Write-NoUsageSummary -ConsumptionResult (Resolve-ConsumptionDataCheck -Window $script:Window -Results @([pscustomobject]@{ Id = 'sub-a'; Name = 'Alpha'; Outcome = 'Pass'; Passed = $true }))
        Write-NoUsageSummary -ConsumptionResult $null
        $script:Printed.Count | Should -Be 0
    }

    It 'is called at the end of both scripts with the consumption check result' {
        $Wrapper = Get-Content -Path (Join-Path $script:RepoRoot 'Run-AllSubscriptions.ps1') -Raw
        $Summary = $Wrapper.IndexOf('================ Summary ================')
        $Summary | Should -BeGreaterThan 0
        $Wrapper.IndexOf('Write-NoUsageSummary -ConsumptionResult $ConsumptionCheck') | Should -BeGreaterThan $Summary
        $Direct = Get-Content -Path (Join-Path $script:RepoRoot 'ResourceInventory.ps1') -Raw
        $Direct | Should -Match '\$script:ConsumptionCheckResult = \$ConsumptionCheck'
        $Direct.IndexOf('Write-NoUsageSummary -ConsumptionResult $script:ConsumptionCheckResult') | Should -BeGreaterThan $Direct.IndexOf('Reporting Data File')
    }
}

Describe 'Get-ConsumptionErrorKind' {
    It 'treats throttling, timeouts and 5xx as transient' {
        Get-ConsumptionErrorKind -Exception (New-StatusException -Message 'x' -Status TooManyRequests) | Should -Be 'Transient'
        Get-ConsumptionErrorKind -Exception (New-StatusException -Message 'x' -Status BadGateway) | Should -Be 'Transient'
        Get-ConsumptionErrorKind -Exception (New-CloudShapedException -Message 'x' -Status InternalServerError) | Should -Be 'Transient'
        Get-ConsumptionErrorKind -Exception ([System.TimeoutException]::new('The operation has timed out.')) | Should -Be 'Transient'
    }

    It 'treats a transfer cut off part-way (Error while copying content to a stream) as transient' {
        Get-ConsumptionErrorKind -Exception ([System.IO.IOException]::new('Error while copying content to a stream.')) | Should -Be 'Transient'
        Get-ConsumptionErrorKind -Exception ([System.Net.Http.HttpRequestException]::new('Error while copying content to a stream.', [System.IO.IOException]::new('Unable to read data from the transport connection.'))) | Should -Be 'Transient'
    }

    It 'treats the refusal of a proxy as transient, whatever its address holds: <Address>' -ForEach @(
        @{ Address = 'http://proxy.example.test:404/' }
        @{ Address = 'http://svc-401:made-pass@proxy.example.test:8080/' }
        @{ Address = 'http://forbidden.example.test:8080/' }
    ) {
        $Refusal = [System.Net.Http.HttpRequestException]::new(("The proxy tunnel request to proxy '{0}' failed with status code '407'." -f $Address))
        Get-ConsumptionErrorKind -Exception $Refusal | Should -Be 'Transient'
        Get-ConsumptionErrorKind -Exception ([System.Exception]::new(('outside: ' + $Refusal.Message), $Refusal)) | Should -Be 'Transient'
    }

    It 'treats 400, 401, 403, 404, and a message without a status code that names one of them or access denied, as permanent' {
        Get-ConsumptionErrorKind -Exception (New-CloudShapedException -Message 'InvalidInput' -Status BadRequest) | Should -Be 'Permanent'
        Get-ConsumptionErrorKind -Exception (New-StatusException -Message 'x' -Status Unauthorized) | Should -Be 'Permanent'
        Get-ConsumptionErrorKind -Exception (New-StatusException -Message 'x' -Status Forbidden) | Should -Be 'Permanent'
        Get-ConsumptionErrorKind -Exception (New-StatusException -Message 'x' -Status NotFound) | Should -Be 'Permanent'
        Get-ConsumptionErrorKind -Exception ([System.Exception]::new('Subscription not found')) | Should -Be 'Permanent'
        Get-ConsumptionErrorKind -Exception ([System.Exception]::new('Access denied.')) | Should -Be 'Permanent'
        Get-ConsumptionErrorKind -Exception ([System.Exception]::new('AuthorizationFailed')) | Should -Be 'Permanent'
        Get-ConsumptionErrorKind -Exception ([System.Exception]::new("The client does not have authorization to perform action 'Microsoft.Commerce/UsageAggregates/read'")) | Should -Be 'Permanent'
        Get-ConsumptionErrorKind -Exception ([System.Exception]::new('Response status code does not indicate success: 401.')) | Should -Be 'Permanent'
    }

    It 'treats a sign-in that cannot be used, without a status code, as permanent, as a 401 is: <Text>' -ForEach @(
        @{ Text = 'Run Connect-AzAccount to login.' }
        @{ Text = 'AADSTS700082: The refresh token has expired due to inactivity.' }
        @{ Text = "The access token is invalid. Code: 'InvalidAuthenticationToken'" }
        @{ Text = "The token has expired. Code: 'ExpiredAuthenticationToken'" }
        @{ Text = 'The access token has expired.' }
        @{ Text = 'Interaction required: the sign-in needs the user.' }
        @{ Text = "The subscription 'sub-a' could not be found." }
    ) {
        Get-ConsumptionErrorKind -Exception ([System.Exception]::new($Text)) | Should -Be 'Permanent'
    }

    It 'still retries an unrecognised error once sign-in and not-found texts are known' {
        # Near the new texts, but none of them.
        Get-ConsumptionErrorKind -Exception ([System.Exception]::new('The remote name could not be resolved.')) | Should -Be 'Transient'
        Get-ConsumptionErrorKind -Exception ([System.Exception]::new('The token request was cancelled.')) | Should -Be 'Transient'
    }

    It 'retries a sign-in service error that names only its code: <Text>' -ForEach @(
        @{ Text = 'AADSTS50000: There was an error issuing a token or an issue with our sign-in service.' }
        @{ Text = 'AADSTS90033: A transient error has occurred. Please try again.' }
        @{ Text = 'AADSTS90055: TenantThrottlingError: There are too many incoming requests.' }
    ) {
        Get-ConsumptionErrorKind -Exception ([System.Exception]::new($Text)) | Should -Be 'Transient'
    }

    It 'reads the messages inside a wrapper: a sign-in that cannot be used, wrapped in a generic error, is not retried' {
        $Inner = [System.Exception]::new("The access token is invalid. Code: 'InvalidAuthenticationToken'")
        Get-ConsumptionErrorKind -Exception ([System.Exception]::new('One or more errors occurred.', $Inner)) | Should -Be 'Permanent'
        Get-ConsumptionErrorKind -Exception ([System.Management.Automation.PSInvalidOperationException]::new('Operation failed.', ([System.Exception]::new('wrapped', ([System.Exception]::new('Run Connect-AzAccount to login.')))))) | Should -Be 'Permanent'
        # The error of an ErrorRecord the outer exception carries is read too.
        $Record = [System.Management.Automation.ErrorRecord]::new([System.Exception]::new('The access token has expired.'), 'TokenExpired', 'AuthenticationError', $null)
        Get-ConsumptionErrorKind -Exception ([System.Management.Automation.RuntimeException]::new('Operation failed.', $null, $Record)) | Should -Be 'Permanent'
        # A wrapper around an error not recognised is retried.
        Get-ConsumptionErrorKind -Exception ([System.Exception]::new('One or more errors occurred.', [System.Exception]::new('An error occurred while sending the request.'))) | Should -Be 'Transient'
    }

    It 'reads the chain to at most 10 errors' {
        $Ex = [System.Exception]::new('Run Connect-AzAccount to login.')
        foreach ($Level in 1..10) { $Ex = [System.Exception]::new('wrapped', $Ex) }
        Get-ConsumptionErrorKind -Exception $Ex | Should -Be 'Transient'
        $Near = [System.Exception]::new('Run Connect-AzAccount to login.')
        foreach ($Level in 1..9) { $Near = [System.Exception]::new('wrapped', $Near) }
        Get-ConsumptionErrorKind -Exception $Near | Should -Be 'Permanent'
    }

    It 'retries a failed token cache check, although Az reports it as a sign-in to set up' {
        # The shape Az gives when two token requests delete each other's
        # token cache test file: its sign-in text, with the cache library's
        # error inside, by message and by type.
        if (-not ('RdaTestFakes.MsalCachePersistenceException' -as [type]))
        {
            Add-Type -TypeDefinition 'namespace RdaTestFakes { public class MsalCachePersistenceException : System.Exception { public MsalCachePersistenceException(string m) : base(m) { } } }'
        }
        $SignIn = 'Your Azure credentials have not been set up or have expired, please run Connect-AzAccount to set up your Azure credentials.'
        $Check = 'Persistence check failed. Data was written but it could not be read. Possible cause: on Linux, LibSecret is installed but D-Bus isn''t running because it cannot be started over SSH.'
        $Library = [RdaTestFakes.MsalCachePersistenceException]::new($Check)
        $Credential = [System.Exception]::new('SharedTokenCacheCredential authentication failed: ' + $Check, $Library)
        Get-ConsumptionErrorKind -Exception ([System.ArgumentException]::new($SignIn, $Credential)) | Should -Be 'Transient'
        Get-ConsumptionErrorKind -Exception ([System.ArgumentException]::new($SignIn + [Environment]::NewLine + 'SharedTokenCacheCredential authentication failed: ' + $Check)) | Should -Be 'Transient'
        Get-ConsumptionErrorKind -Exception ([System.ArgumentException]::new($SignIn, [RdaTestFakes.MsalCachePersistenceException]::new('stand-in: other text'))) | Should -Be 'Transient'
    }

    It 'does not retry a failed token cache check when the same error also names a refusal, a bad request or not found: <Text>' -ForEach @(
        @{ Text = "The client does not have authorization to perform action 'Microsoft.Commerce/UsageAggregates/read'" }
        @{ Text = 'Access denied.' }
        @{ Text = 'Response status code does not indicate success: 403 (Forbidden).' }
        @{ Text = 'BadRequest: the request is not valid.' }
        @{ Text = "The subscription 'sub-a' could not be found." }
    ) {
        $SignIn = 'Your Azure credentials have not been set up or have expired, please run Connect-AzAccount to set up your Azure credentials.'
        $Cache = [System.Exception]::new('SharedTokenCacheCredential authentication failed: Persistence check failed. Data was written but it could not be read.', [System.Exception]::new('Persistence check failed. Data was written but it could not be read.'))
        Get-ConsumptionErrorKind -Exception ([System.Exception]::new($Text, [System.ArgumentException]::new($SignIn, $Cache))) | Should -Be 'Permanent'
        Get-ConsumptionErrorKind -Exception ([System.ArgumentException]::new($SignIn, [System.Exception]::new($Text, $Cache))) | Should -Be 'Permanent'
    }

    It 'still does not retry the same sign-in text without a failed token cache check' {
        $SignIn = 'Your Azure credentials have not been set up or have expired, please run Connect-AzAccount to set up your Azure credentials.'
        Get-ConsumptionErrorKind -Exception ([System.ArgumentException]::new($SignIn)) | Should -Be 'Permanent'
        Get-ConsumptionErrorKind -Exception ([System.ArgumentException]::new($SignIn, [System.Exception]::new('AADSTS700082: The refresh token has expired due to inactivity.'))) | Should -Be 'Permanent'
        # A failed token cache check further down than the 10 errors read is not seen.
        $Deep = [System.Exception]::new('Persistence check failed.')
        foreach ($Level in 1..9) { $Deep = [System.Exception]::new('wrapped', $Deep) }
        Get-ConsumptionErrorKind -Exception ([System.ArgumentException]::new($SignIn, $Deep)) | Should -Be 'Permanent'
    }

    It 'treats an error it does not recognise, and any other status code, as transient' {
        Get-ConsumptionErrorKind -Exception ([System.Net.Http.HttpRequestException]::new('An error occurred while sending the request.')) | Should -Be 'Transient'
        Get-ConsumptionErrorKind -Exception ([System.Exception]::new('stand-in: something went wrong')) | Should -Be 'Transient'
        Get-ConsumptionErrorKind -Exception (New-StatusException -Message 'x' -Status Conflict) | Should -Be 'Transient'
    }
}

Describe 'Invoke-ConsumptionDataCheck across subscriptions' {
    BeforeEach {
        Mock Start-Sleep { }
        Mock Write-Host { }
        Mock Get-AzContext { [pscustomobject]@{ Name = 'original'; Subscription = [pscustomobject]@{ Id = 'original-sub' } } }
        Mock Set-AzContext { [pscustomobject]@{ Subscription = [pscustomobject]@{ Id = $Subscription } } } -ParameterFilter { $null -ne $Subscription }
        Mock Set-AzContext { $Context } -ParameterFilter { $null -ne $Context }
        $script:Subs = @(
            [pscustomobject]@{ Id = 'sub-a'; Name = 'Alpha' }
            [pscustomobject]@{ Id = 'sub-b'; Name = 'Bravo' }
            [pscustomobject]@{ Id = 'sub-c'; Name = 'Charlie' }
        )
    }

    It 'checks every subscription and lists all failures, not just the first' {
        Mock Invoke-AzRestMethod { New-ResourceCountResponse -Counts @{ 'sub-a' = 3; 'sub-b' = 4; 'sub-c' = 5 } }
        Mock Get-UsageAggregatesPage { if ($SubscriptionId -eq 'sub-b') { New-UsagePage -Quantities @(2) } else { New-UsagePage } }

        $Result = Invoke-ConsumptionDataCheck -Subscriptions $script:Subs -Window $script:Window
        $Result.ShouldBlock | Should -BeTrue
        @($Result.Results).Count | Should -Be 3
        @($Result.Failed | ForEach-Object { $_.Name }) | Should -Be @('Alpha', 'Charlie')
        Should -Invoke Get-UsageAggregatesPage -Times 3 -Exactly

        $script:Printed = [System.Collections.Generic.List[string]]::new()
        Mock Write-Host { $script:Printed.Add([string]$Object) }
        Write-ConsumptionDataCheckReport -Result $Result
        $Text = $script:Printed -join "`n"
        $Text | Should -Match 'Alpha \(sub-a\): NoRows'
        $Text | Should -Match 'Charlie \(sub-c\): NoRows'
        $Text | Should -Not -Match 'Bravo \(sub-b\)'
        $Text | Should -Match '2026-09-25 to 2026-10-25'
        $Text | Should -Match 'Microsoft\.Commerce/UsageAggregates/read'
        $Text | Should -Match 'Cost Management Reader does NOT'
        $Text | Should -Match 'CSP'
        $Text | Should -Match '-SkipConsumption'
    }

    It 'exempts a subscription with zero resources without querying its usage' {
        Mock Invoke-AzRestMethod { New-ResourceCountResponse -Counts @{ 'sub-a' = 3; 'sub-b' = 0; 'sub-c' = 5 } }
        Mock Get-UsageAggregatesPage { New-UsagePage -Quantities @(1) }
        $Result = Invoke-ConsumptionDataCheck -Subscriptions $script:Subs -Window $script:Window
        $Result.ShouldBlock | Should -BeFalse
        @($Result.Exempt | ForEach-Object { $_.Id }) | Should -Be @('sub-b')
        Should -Invoke Get-UsageAggregatesPage -Times 0 -Exactly -ParameterFilter { $SubscriptionId -eq 'sub-b' }
        Should -Invoke Get-UsageAggregatesPage -Times 2 -Exactly
    }

    It 'checks every subscription when the resource count query fails (no exemption on unknown counts)' {
        Mock Invoke-AzRestMethod { [pscustomobject]@{ StatusCode = 403; Content = '{}' } }
        Mock Get-UsageAggregatesPage { New-UsagePage -Quantities @(1) }
        $Result = Invoke-ConsumptionDataCheck -Subscriptions $script:Subs -Window $script:Window
        $Result.Exempt.Count | Should -Be 0
        Should -Invoke Get-UsageAggregatesPage -Times 3 -Exactly
    }

    It 'retries a usage query that fails with a failed token cache check, and passes on the answer' {
        Mock Invoke-AzRestMethod { New-ResourceCountResponse -Counts @{ 'sub-a' = 1; 'sub-b' = 1; 'sub-c' = 1 } }
        $script:CacheCheckFailed = $false
        Mock Get-UsageAggregatesPage {
            if ($SubscriptionId -eq 'sub-b' -and -not $script:CacheCheckFailed)
            {
                $script:CacheCheckFailed = $true
                throw [System.ArgumentException]::new('Your Azure credentials have not been set up or have expired, please run Connect-AzAccount to set up your Azure credentials.', [System.Exception]::new('SharedTokenCacheCredential authentication failed: Persistence check failed. Data was written but it could not be read.'))
            }
            New-UsagePage -Quantities @(1)
        }
        $Result = Invoke-ConsumptionDataCheck -Subscriptions $script:Subs -Window $script:Window
        $Result.ShouldBlock | Should -BeFalse
        @($Result.Results | ForEach-Object { $_.Outcome }) | Should -Be @('Pass', 'Pass', 'Pass')
        Should -Invoke Get-UsageAggregatesPage -Times 2 -Exactly -ParameterFilter { $SubscriptionId -eq 'sub-b' }
        Should -Invoke Start-Sleep -Times 1 -Exactly -ParameterFilter { $Seconds -eq 2 }
    }

    It 'passes when every subscription returns a positive quantity, and leaves the Azure context alone' {
        Mock Invoke-AzRestMethod { New-ResourceCountResponse -Counts @{ 'sub-a' = 1; 'sub-b' = 1; 'sub-c' = 1 } }
        Mock Get-UsageAggregatesPage { New-UsagePage -Quantities @(0.5) }
        $Result = Invoke-ConsumptionDataCheck -Subscriptions $script:Subs -Window $script:Window
        $Result.ShouldBlock | Should -BeFalse
        Should -Invoke Set-AzContext -Times 0 -Exactly
        Should -Invoke Get-AzContext -Times 0 -Exactly
    }
}

Describe 'Run-AllSubscriptions.ps1 consumption data check block' {
    BeforeAll {
        $WrapperPath = Join-Path $script:RepoRoot 'Run-AllSubscriptions.ps1'
        $Tokens = $null
        $Errors = $null
        $Ast = [System.Management.Automation.Language.Parser]::ParseFile($WrapperPath, [ref]$Tokens, [ref]$Errors)
        $Top = @($Ast.EndBlock.Statements)
        $script:ScopeIndex = -1
        for ($I = 0; $I -lt $Top.Count; $I++)
        {
            if ($Top[$I].Extent.Text -match '^\$ConsumptionCheckScope\s*=') { $script:ScopeIndex = $I; break }
        }
        if ($script:ScopeIndex -lt 0) { throw 'The consumption data check block was not found in Run-AllSubscriptions.ps1.' }
        $script:CheckBlock = [scriptblock]::Create(($Top[$script:ScopeIndex].Extent.Text + "`n" + $Top[$script:ScopeIndex + 1].Extent.Text))

        $script:FirstInventoryIndex = -1
        for ($I = 0; $I -lt $Top.Count; $I++)
        {
            if ($Top[$I].Extent.Text -match "ResourceInventory\.ps1'|Run-AllSubscriptions\.Stream\.ps1|Get-RecommendedParallelism") { $script:FirstInventoryIndex = $I; break }
        }
        $script:OldGateRemoved = ((Get-Content -Path $WrapperPath -Raw) -notmatch 'Test-ConsumptionAccess|ConsumptionProbeSub')

        # The wrapper defines Exit-Wrapper in RunAllSubscriptions.Functions.ps1;
        # a stub is enough for the mock to replace.
        function Exit-Wrapper { param([int]$Code = 0) }
    }

    BeforeEach {
        Mock Write-Host { }
        Mock Exit-Wrapper { throw ('EXIT {0}' -f $Code) }
        Mock Invoke-AzRestMethod { New-ResourceCountResponse -Counts @{ 'sub-a' = 2; 'sub-b' = 2 } }
        Mock Set-AzContext { [pscustomobject]@{ Subscription = [pscustomobject]@{ Id = $Subscription } } }
        Mock Get-AzContext { $null }
        # The wrapper's variables the check block reads, in script scope so the
        # dot-sourced block resolves them.
        $script:Subscriptions = @([pscustomobject]@{ Id = 'sub-a'; Name = 'Alpha' }, [pscustomobject]@{ Id = 'sub-b'; Name = 'Bravo' })
        $script:CompletedIds = @()
        $script:Resume = $false
        $script:SkipConsumption = $false
        $script:AccessProbed = @()
        # Computed once by the wrapper just before this block.
        $script:ConsumptionWindow = $script:Window
    }

    AfterAll {
        Remove-Variable -Name Subscriptions, CompletedIds, Resume, SkipConsumption, AccessProbed, ConsumptionWindow -Scope Script -ErrorAction SilentlyContinue
    }

    It 'checks the window computed once before it (the one passed to every subscription)' {
        $script:ConsumptionWindow = Get-ConsumptionWindow -Now ([datetime]'2026-01-15T23:59:00')
        Mock Get-UsageAggregatesPage { New-UsagePage -Quantities @(3) }
        { . $script:CheckBlock } | Should -Not -Throw
        Should -Invoke Get-UsageAggregatesPage -Times 2 -Exactly -ParameterFilter { $ReportedStartTime -eq [datetime]'2025-12-15' -and $ReportedEndTime -eq [datetime]'2026-01-14' }
        $Text = Get-Content -Path (Join-Path $script:RepoRoot 'Run-AllSubscriptions.ps1') -Raw
        $Text.IndexOf('$ConsumptionWindow = Get-ConsumptionWindow') | Should -BeLessThan $Text.IndexOf('$ConsumptionCheckScope =')
        $Text.IndexOf('$ConsumptionWindow = Get-ConsumptionWindow') | Should -BeGreaterThan 0
    }

    It 'runs before parallelism tuning and before any inventory invocation, and replaces the first-subscription gate' {
        $script:FirstInventoryIndex | Should -BeGreaterThan $script:ScopeIndex
        $script:OldGateRemoved | Should -BeTrue
    }

    It 'exits 1 (before inventory starts) when consumption returns no values' {
        Mock Get-UsageAggregatesPage { New-UsagePage }
        { . $script:CheckBlock } | Should -Throw 'EXIT 1'
        Should -Invoke Get-UsageAggregatesPage -Times 2 -Exactly
    }

    It 'continues when every subscription returns values' {
        Mock Get-UsageAggregatesPage { New-UsagePage -Quantities @(3) }
        { . $script:CheckBlock } | Should -Not -Throw
        Should -Invoke Exit-Wrapper -Times 0 -Exactly
    }

    It 'skips the check entirely under -SkipConsumption' {
        $script:SkipConsumption = $true
        Mock Get-UsageAggregatesPage { New-UsagePage }
        { . $script:CheckBlock } | Should -Not -Throw
        Should -Invoke Get-UsageAggregatesPage -Times 0 -Exactly
        Should -Invoke Invoke-AzRestMethod -Times 0 -Exactly
    }

    It 'on -Resume checks only the subscriptions this run will process' {
        $script:Resume = $true
        $script:CompletedIds = @('sub-a')
        Mock Get-UsageAggregatesPage { New-UsagePage -Quantities @(3) }
        { . $script:CheckBlock } | Should -Not -Throw
        Should -Invoke Get-UsageAggregatesPage -Times 1 -Exactly -ParameterFilter { $SubscriptionId -eq 'sub-b' }
        Should -Invoke Get-UsageAggregatesPage -Times 0 -Exactly -ParameterFilter { $SubscriptionId -eq 'sub-a' }
    }

    It 'passes the role check records in: no usage with the permission confirmed by both answers continues' {
        $script:AccessProbed = @(
            [pscustomobject]@{ Id = 'sub-a'; UsageVerdict = 'Yes'; Assignments = [pscustomobject]@{ UsageGrantedBy = @('Reader at subscription') } }
            [pscustomobject]@{ Id = 'sub-b'; UsageVerdict = 'Yes'; Assignments = [pscustomobject]@{ UsageGrantedBy = @('Reader at subscription') } }
        )
        Mock Get-UsageAggregatesPage { New-UsagePage }
        . $script:CheckBlock
        Should -Invoke Exit-Wrapper -Times 0 -Exactly
        @($ConsumptionCheck.NoUsage | ForEach-Object { $_.Id }) | Should -Be @('sub-a', 'sub-b')
    }

    It 'still exits 1 on no usage when the usage permission is not confirmed by both answers' {
        $script:AccessProbed = @(
            [pscustomobject]@{ Id = 'sub-a'; UsageVerdict = 'Yes'; Assignments = [pscustomobject]@{ UsageGrantedBy = @('Reader at subscription') } }
            [pscustomobject]@{ Id = 'sub-b'; UsageVerdict = 'YesPermissionsOnly'; Assignments = [pscustomobject]@{ UsageGrantedBy = @() } }
        )
        Mock Get-UsageAggregatesPage { New-UsagePage }
        { . $script:CheckBlock } | Should -Throw 'EXIT 1'
    }
}

Describe 'ResourceInventory.ps1 direct run' {
    BeforeAll {
        # Runs the real script in a child pwsh with Azure replaced by stubs. The
        # stubbed 'az graph' call is the first inventory step after setup; it
        # writes a marker and exits 3, so reaching inventory is observable and
        # nothing past it runs.
        $script:Harness = Join-Path $TestDrive 'harness.ps1'
        @'
param([string]$Root, [string]$Out, [string]$Mode, [switch]$SkipConsumption)
$Global:RdaSessionInitialized = $true
$Global:AzPowerShellLoaded = $true
$Global:PlatformOS = 'PowerShell Unix'
$TestSub = '12345678-1234-1234-1234-123456789012'
function global:Invoke-StandInGraph
{
    $Joined = $args -join ' '
    if ($Joined -like 'account show*') { return ('{{"user":{{"name":"tester"}},"tenantId":"{0}"}}' -f $TestSub) }
    if ($Joined -like 'account list*') { return ('[{{"id":"{0}","name":"Placeholder subscription","tenantId":"{0}"}}]' -f $TestSub) }
    if ($Joined -like 'graph*') { Set-Content -Path $env:RDA_TEST_INVENTORY_MARKER -Value 'inventory started'; exit 3 }
    return $null
}
function global:Get-AzContext { [pscustomobject]@{ Tenant = [pscustomobject]@{ Id = $TestSub }; Subscription = [pscustomobject]@{ Id = $TestSub } } }
function global:Set-AzContext { param($Subscription, $Context, $Scope) [pscustomobject]@{ Subscription = [pscustomobject]@{ Id = $(if ($Subscription) { $Subscription } else { $TestSub }) } } }
# The up-front role check sees Reader at the subscription, so these runs reach
# the consumption check. RDA_TEST_ROLES 'permissions-only' hides the role
# assignments, so only Azure's answer grants the usage permission.
function global:Get-AzAccessToken { param($ResourceUrl) [pscustomobject]@{ Token = ('e30.' + [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes('{"oid":"test-oid"}')).TrimEnd('=') + '.sig') } }
function global:Invoke-AzRestMethod
{
    param($Method, $Path, $Payload, $Uri)
    if ($Path -match '/roleAssignments\?' -and $env:RDA_TEST_ROLES -eq 'permissions-only') { return [pscustomobject]@{ StatusCode = 200; Content = '{"value":[]}' } }
    if ($Path -match '/roleAssignments\?') { return [pscustomobject]@{ StatusCode = 200; Content = (@{ value = @(@{ properties = @{ roleDefinitionId = "/subscriptions/$TestSub/providers/Microsoft.Authorization/roleDefinitions/reader"; scope = "/subscriptions/$TestSub"; principalId = 'test-oid'; principalType = 'ServicePrincipal' } }) } | ConvertTo-Json -Depth 10) } }
    if ($Path -match '/roleDefinitions/') { return [pscustomobject]@{ StatusCode = 200; Content = (@{ properties = @{ roleName = 'Reader'; type = 'BuiltInRole'; permissions = @(@{ actions = @('*/read'); notActions = @() }) } } | ConvertTo-Json -Depth 10) } }
    if ($Path -match '/providers/Microsoft\.Authorization/permissions\?') { return [pscustomobject]@{ StatusCode = 200; Content = (@{ value = @(@{ actions = @('*/read'); notActions = @() }) } | ConvertTo-Json -Depth 10) } }
    if ($Path -match '/providers/Microsoft\.Commerce/UsageAggregates\?')
    {
        Add-Content -Path $env:RDA_TEST_USAGE_MARKER -Value 'usage queried'
        $Rows = if ($env:RDA_TEST_MODE -eq 'values') { @(@{ properties = @{ quantity = 2 } }) } else { @() }
        return [pscustomobject]@{ StatusCode = 200; Content = (@{ value = $Rows } | ConvertTo-Json -Depth 10) }
    }
    [pscustomobject]@{ StatusCode = 200; Content = ('{{"data":[{{"subscriptionId":"{0}","ResourceCount":4}}]}}' -f $TestSub) }
}
# Az PowerShell sign-in, subscription list and Resource Graph paging on top of the stand-ins above.
. $env:RDA_AZPS_STANDINS
$env:RDA_TEST_MODE = $Mode
$Extra = @{}
if ($SkipConsumption) { $Extra.SkipConsumption = $true }
& (Join-Path $Root 'ResourceInventory.ps1') -SubscriptionID $TestSub -OutputDirectory $Out @Extra
exit $LASTEXITCODE
'@ | Set-Content -Path $script:Harness -Encoding utf8

        function Invoke-DirectRun
        {
            param([string]$Mode, [switch]$SkipConsumption, [string]$Roles = 'reader')
            $Out = Join-Path $TestDrive ('out-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
            New-Item -ItemType Directory -Path $Out -Force | Out-Null
            $env:RDA_TEST_INVENTORY_MARKER = Join-Path $Out 'inventory.marker'
            $env:RDA_TEST_USAGE_MARKER = Join-Path $Out 'usage.marker'
            $env:RDA_TEST_ROLES = $Roles
            $PwshArgs = @('-NoProfile', '-NonInteractive', '-File', $script:Harness, '-Root', $script:RepoRoot, '-Out', $Out, '-Mode', $Mode)
            if ($SkipConsumption) { $PwshArgs += '-SkipConsumption' }
            # ResourceInventory.ps1 reads ./Version.json from the current folder.
            Push-Location $script:RepoRoot
            try { $Output = & (Join-Path $PSHOME 'pwsh') @PwshArgs 2>&1 | Out-String }
            finally { Pop-Location }
            [pscustomobject]@{
                ExitCode          = $LASTEXITCODE
                Output            = $Output
                InventoryReached  = (Test-Path -Path $env:RDA_TEST_INVENTORY_MARKER)
                UsageQueried      = (Test-Path -Path $env:RDA_TEST_USAGE_MARKER)
            }
        }
    }

    AfterAll {
        Remove-Item Env:\RDA_TEST_INVENTORY_MARKER, Env:\RDA_TEST_USAGE_MARKER, Env:\RDA_TEST_ROLES -ErrorAction SilentlyContinue
    }

    It 'exits 1 before any inventory or collector work when consumption returns no values and only Azure grants the usage permission' {
        $Run = Invoke-DirectRun -Mode 'empty' -Roles 'permissions-only'
        $Run.ExitCode | Should -Be 1
        $Run.UsageQueried | Should -BeTrue
        $Run.InventoryReached | Should -BeFalse
        $Run.Output | Should -Match 'Placeholder subscription \(12345678-1234-1234-1234-123456789012\): NoRows'
    }

    It 'passes the role check records in: no values with the usage permission confirmed by both answers continues with a warning' {
        $Run = Invoke-DirectRun -Mode 'empty'
        $Run.UsageQueried | Should -BeTrue
        $Run.InventoryReached | Should -BeTrue
        $Run.ExitCode | Should -Be 3
        $Run.Output | Should -Match '\[NoUsage\] Placeholder subscription - the query succeeded but returned no usage rows; the usage permission is confirmed by the role assignments and by Azure \(Reader at subscription\)'
        $Run.Output | Should -Match 'WARNING: no usage above zero for '
    }

    It 'continues into inventory when consumption returns values' {
        $Run = Invoke-DirectRun -Mode 'values'
        $Run.InventoryReached | Should -BeTrue
        $Run.ExitCode | Should -Be 3
        $Run.Output | Should -Match 'Consumption data confirmed'
    }

    It 'does not check consumption under -SkipConsumption' {
        $Run = Invoke-DirectRun -Mode 'empty' -SkipConsumption
        $Run.UsageQueried | Should -BeFalse
        $Run.InventoryReached | Should -BeTrue
    }
}
