# =============================================================================
# ConsumptionReservationToken.Tests.ps1
#
# Under -Obfuscate a consumption row's ReservationId and ReservationOrderId each
# hold the run's free-text token of the value (Protect-FreeTextValue), so the
# rows of one reservation share one token, two reservations stay apart, and
# Reveal (-Fields FreeText) gives the real value back from the dictionary's
# FreeTextMap. An empty cell stays empty. With no free-text dictionary set the
# cell is 'obfuscated', never the real value.
#
# The row masking (Protect-RdaUsageRow, which a run and Protect-RdaReport.ps1
# both use) and the dictionary build are taken from ResourceInventory.ps1 with
# the PowerShell AST. Reservation ids are made at run time; the subscription id
# is the documentation placeholder.
#
# Run with: Invoke-Pester ./Tests/ConsumptionReservationToken.Tests.ps1 -Output Detailed
# =============================================================================

[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidGlobalVars', '', Justification = 'The lifted script code keeps its state in globals.')]
param()

BeforeAll {
    $script:Root = Split-Path $PSScriptRoot -Parent
    $Ast = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $script:Root 'ResourceInventory.ps1'), [ref]$null, [ref]$null)
    foreach ($Name in @('Get-ObfuscationPrefix', 'New-ObfuscatedNameToken', 'Get-ObfuscationSubscriptionIndex', 'Test-RdaTenantScopeIdMaskable', 'Get-ObfuscatedResourceId', 'Protect-RdaUsageRow', 'Get-RdaObfuscationDictionary'))
    {
        $Fn = @($Ast.FindAll({ param($N) $N -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $N.Name -eq $Name }, $false))
        if ($Fn.Count -ne 1) { throw "$Name was not found in ResourceInventory.ps1." }
        . ([scriptblock]::Create($Fn[0].Extent.Text))
    }
    # Protect-FreeTextValue, as the run loads it.
    . (Join-Path $script:Root 'Functions/ResourceInventory.Functions.ps1')

    $script:Sub = '12345678-1234-1234-1234-123456789012'   # Azure docs placeholder
    $script:Uri = "/subscriptions/$script:Sub/resourceGroups/rg-app/providers/Microsoft.Compute/virtualMachines/vm-a"

    function Initialize-ObfuscationState
    {
        param([switch]$NoFreeText)
        $Global:Subscriptions = @([pscustomobject]@{ id = $script:Sub; name = 'Demo Subscription' })
        $Global:ResourceIdDictionary = New-Object 'System.Collections.Generic.Dictionary[string,string]' ([System.StringComparer]::OrdinalIgnoreCase)
        $Global:ResourceNameDictionary = New-Object 'System.Collections.Generic.Dictionary[string,string]' ([System.StringComparer]::OrdinalIgnoreCase)
        $Global:ResourceSubscriptionDictionary = New-Object 'System.Collections.Generic.Dictionary[string,string]' ([System.StringComparer]::OrdinalIgnoreCase)
        $Global:ResourceResourceGroupDictionary = New-Object 'System.Collections.Generic.Dictionary[string,string]' ([System.StringComparer]::OrdinalIgnoreCase)
        $Global:TagValueDictionary = New-Object 'System.Collections.Generic.Dictionary[string,string]'
        $Global:FreeTextDictionary = if ($NoFreeText) { $null } else { New-Object 'System.Collections.Generic.Dictionary[string,string]' }
        $Global:ObfuscationSubscriptionTokens = @{}
        $Global:ObfuscationResourceGroupTokens = @{}
        $Global:ObfuscationSubscriptionIndex = $null
    }

    # One consumption row and its InstanceData object, masked as a -Obfuscate run masks it.
    function Get-MaskedUsageRow
    {
        param([string]$ReservationId, [string]$ReservationOrderId)
        $Row = [pscustomobject]@{ InstanceData = ''; ResourceId = $script:Uri; ReservationId = $ReservationId; ReservationOrderId = $ReservationOrderId }
        $Instance = [pscustomobject]@{ 'Microsoft.Resources' = [pscustomobject]@{ ResourceUri = $script:Uri; Location = 'westeurope'; additionalInfo = [pscustomobject]@{ ConsumptionMeter = '' } } }
        Protect-RdaUsageRow -Row $Row -InstanceObject $Instance
        $Row
    }

    $script:ResA = [guid]::NewGuid().ToString()
    $script:OrderA = [guid]::NewGuid().ToString()
    $script:ResB = [guid]::NewGuid().ToString()
    $script:OrderB = [guid]::NewGuid().ToString()
    $script:TokenShape = '^(prod|nonprod)_[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
}

AfterAll {
    foreach ($Name in @('Subscriptions', 'ResourceIdDictionary', 'ResourceNameDictionary', 'ResourceSubscriptionDictionary', 'ResourceResourceGroupDictionary', 'TagValueDictionary', 'FreeTextDictionary', 'ObfuscationSubscriptionTokens', 'ObfuscationResourceGroupTokens', 'ObfuscationSubscriptionIndex'))
    {
        Remove-Variable -Name $Name -Scope Global -ErrorAction SilentlyContinue
    }
}

Describe 'Consumption reservation ids under -Obfuscate' {
    BeforeEach { Initialize-ObfuscationState }

    It 'gives a reservation and its order their own token, the same on every row of that reservation' {
        $One = Get-MaskedUsageRow -ReservationId $script:ResA -ReservationOrderId $script:OrderA
        $Two = Get-MaskedUsageRow -ReservationId $script:ResA -ReservationOrderId $script:OrderA
        $Other = Get-MaskedUsageRow -ReservationId $script:ResB -ReservationOrderId $script:OrderB
        $One.ReservationId | Should -Match $script:TokenShape
        $One.ReservationOrderId | Should -Match $script:TokenShape
        $Two.ReservationId | Should -BeExactly $One.ReservationId
        $Two.ReservationOrderId | Should -BeExactly $One.ReservationOrderId
        $Other.ReservationId | Should -Not -Be $One.ReservationId
        $Other.ReservationOrderId | Should -Not -Be $One.ReservationOrderId
        $One.ReservationId | Should -Not -Be $One.ReservationOrderId
    }

    It 'gives a token that holds no part of the real reservation or order id' {
        $Row = Get-MaskedUsageRow -ReservationId $script:ResA -ReservationOrderId $script:OrderA
        foreach ($Pair in @(, @($Row.ReservationId, $script:ResA)) + @(, @($Row.ReservationOrderId, $script:OrderA)))
        {
            $Pair[0] | Should -Not -Match ([regex]::Escape($Pair[1]))
            # No 8 hex digits in a row of the real id may show in the token.
            $TokenHex = ($Pair[0] -replace '-', '').ToLowerInvariant()
            $RealHex = ($Pair[1] -replace '-', '').ToLowerInvariant()
            $Held = @(0..($RealHex.Length - 8) | ForEach-Object { $RealHex.Substring($_, 8) } | Where-Object { $TokenHex.Contains($_) })
            $Held | Should -BeNullOrEmpty -Because ('the token {0} must not hold any part of the real id' -f $Pair[0])
        }
    }

    It 'files each token in the dictionary''s FreeTextMap under its real value' {
        $Row = Get-MaskedUsageRow -ReservationId $script:ResA -ReservationOrderId $script:OrderA
        $Map = (Get-RdaObfuscationDictionary).FreeTextMap
        $Map[$Row.ReservationId] | Should -BeExactly $script:ResA
        $Map[$Row.ReservationOrderId] | Should -BeExactly $script:OrderA
    }

    It 'leaves an empty reservation cell empty' {
        $Row = Get-MaskedUsageRow -ReservationId '' -ReservationOrderId ''
        $Row.ReservationId | Should -BeExactly ''
        $Row.ReservationOrderId | Should -BeExactly ''
    }

    It 'writes ''obfuscated'', never the real value, when no free-text dictionary is set' {
        Initialize-ObfuscationState -NoFreeText
        $Row = Get-MaskedUsageRow -ReservationId $script:ResA -ReservationOrderId $script:OrderA
        $Row.ReservationId | Should -BeExactly 'obfuscated'
        $Row.ReservationOrderId | Should -BeExactly 'obfuscated'
    }

    It 'gives the real reservation and order back with Reveal -Fields FreeText' {
        $Row = Get-MaskedUsageRow -ReservationId $script:ResA -ReservationOrderId $script:OrderA
        $Dir = Join-Path $TestDrive ('rsv_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
        $Stage = Join-Path $Dir 'stage'
        New-Item -ItemType Directory -Path $Stage -Force | Out-Null
        @($Row | Select-Object ResourceId, ReservationId, ReservationOrderId) | Export-Csv -LiteralPath (Join-Path $Stage 'Consumption_R.csv') -NoTypeInformation -Encoding utf8
        $Zip = Join-Path $Dir 'ResourcesReport_R.zip'
        Compress-Archive -Path (Join-Path $Stage '*') -DestinationPath $Zip -Force
        $Dict = Join-Path $Dir 'ObfuscationDictionary_R.json'
        Get-RdaObfuscationDictionary | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $Dict -Encoding utf8
        $Out = Join-Path $Dir 'out.zip'
        & (Join-Path $script:Root 'Reveal.ps1') -InputZip $Zip -DictionaryPath $Dict -Fields FreeText -OutputZip $Out *>&1 | Out-Null
        $Ex = Join-Path $Dir 'ex'
        Expand-Archive -Path $Out -DestinationPath $Ex -Force
        $Back = @(Import-Csv -LiteralPath (Join-Path $Ex 'Consumption_R.csv'))[0]
        $Back.ReservationId | Should -BeExactly $script:ResA
        $Back.ReservationOrderId | Should -BeExactly $script:OrderA
    }
}
