# Requires -Modules Pester
# =============================================================================
# LogLineTag.Tests.ps1
#
# Write-Log starts a line with the first 8 characters of the current
# subscription id, in brackets, when the run is for one subscription.
#
# WHY THIS TEST EXISTS
# --------------------
# Write-Log finds the id by the variable name SubscriptionID. The Resource Graph
# query functions have a parameter of that name that holds a list of ids, so the
# lines written during a query must take the id from the running script: the full
# tag in a run for one subscription, none in a run over several.
#
# The seam: a small script stands in for ResourceInventory.ps1 and holds its own
# Invoke-DiscoveryGraphQuery, taken from its text. The query functions, the
# network wait and Write-Log are the real ones; the Azure call, the health check
# and the pauses are mocks. No Azure.
#
# Run with:
#   Invoke-Pester ./Tests/LogLineTag.Tests.ps1 -Output Detailed
# =============================================================================

BeforeAll {
    $script:RepoRoot = Split-Path $PSScriptRoot -Parent
    . (Join-Path (Split-Path $PSScriptRoot -Parent) 'Functions/Common.Functions.ps1')
    . (Join-Path (Split-Path $PSScriptRoot -Parent) 'Functions/ResourceInventory.Functions.ps1')
    function Invoke-AzRestMethod { param($Method, $Path, $Payload) }

    $script:IdA = 'aaaaaaaa-0000-4000-8000-000000000001'
    $script:IdB = 'bbbbbbbb-0000-4000-8000-000000000002'

    $Ast = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $script:RepoRoot 'ResourceInventory.ps1'), [ref]$null, [ref]$null)
    $Query = @($Ast.FindAll({ param($N) $N -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $N.Name -eq 'Invoke-DiscoveryGraphQuery' }, $true))
    if ($Query.Count -ne 1) { throw "expected one Invoke-DiscoveryGraphQuery in ResourceInventory.ps1, found $($Query.Count)" }

    # The parameters of ResourceInventory.ps1 the query function reads, a line before the query, the query.
    $script:RunScript = Join-Path $TestDrive 'run.ps1'
    Set-Content -LiteralPath $script:RunScript -Encoding utf8 -Value (@(
            'param([string]$SubscriptionID, [switch]$RunAllSubs, [string[]]$Scope)'
            $Query[0].Extent.Text
            'Write-Log -Message ''before the query'' -Severity ''Info'''
            'try { $null = Invoke-DiscoveryGraphQuery -Query ''resources'' -SubscriptionId $Scope } catch { $null = $_ }'
        ) -join "`n")

    # Functions with a parameter of that name, called from a script that has the id, or has none at all.
    $script:CallerText = @(
        'function Write-FromList { param([string[]]$SubscriptionId) Write-Log -Message (''list of '' + @($SubscriptionId).Count) -Severity ''Info'' }'
        'function Write-FromText { param([string]$SubscriptionId) Write-Log -Message ''text'' -Severity ''Info'' }'
        'Set-StrictMode -Version Latest'
        'Write-FromList -SubscriptionId $Scope'
        'Write-FromText -SubscriptionId $Text'
    ) -join "`n"

    # The console lines a script writes, in order.
    function Get-LogLine([string]$Path, [hashtable]$Arguments)
    {
        @(& $Path @Arguments 6>&1 | Where-Object { $_ -is [System.Management.Automation.InformationRecord] } | ForEach-Object { [string]$_.MessageData.Message })
    }
}

Describe 'The subscription tag of a log line' {

    BeforeEach {
        Reset-RdaNetworkState
        Mock Start-Sleep { }
        Mock Exit-RdaProcess { }
        Mock Test-RdaAzureEndpoint { [pscustomobject]@{ Ok = $false; Status = $null; Failure = 'DNS failed' } }
        Mock Invoke-AzRestMethod { throw [System.Net.Http.HttpRequestException]::new('Name or service not known', [System.Net.Sockets.SocketException]::new([int][System.Net.Sockets.SocketError]::HostNotFound)) }
    }

    AfterEach {
        Reset-RdaNetworkState
    }

    It 'is the first 8 characters of the id on every line of a run for one subscription, the lines of a Resource Graph query too' {
        $Lines = @(Get-LogLine $script:RunScript @{ SubscriptionID = $script:IdA; RunAllSubs = $true; Scope = @($script:IdA) })
        @($Lines | Where-Object { $_ -like '*Azure could not be reached during a Resource Graph query*' }).Count | Should -Be 1 -Because 'the query must have written its line, or the test proves nothing'
        @($Lines | Where-Object { -not $_.StartsWith('[aaaaaaaa] ', [System.StringComparison]::Ordinal) }) | Should -BeNullOrEmpty
        $Lines[0] | Should -BeExactly '[aaaaaaaa] before the query'
    }

    It 'is on the line that stops a direct run for one subscription' {
        $Lines = @(Get-LogLine $script:RunScript @{ SubscriptionID = $script:IdA; Scope = @($script:IdA) })
        $Lines[-1] | Should -BeLike ('`[aaaaaaaa`] Resource discovery failed for subscription ' + $script:IdA + '*')
    }

    It 'is on no line of a direct run over several subscriptions, and the lines are otherwise the same' {
        $One = @(Get-LogLine $script:RunScript @{ SubscriptionID = $script:IdA; RunAllSubs = $true; Scope = @($script:IdA) })
        Reset-RdaNetworkState
        $Many = @(Get-LogLine $script:RunScript @{ RunAllSubs = $true; Scope = @($script:IdA, $script:IdB) })
        $Many.Count | Should -BeGreaterThan 3
        $Many[0] | Should -BeExactly 'before the query'
        ($Many -join "`n") | Should -BeExactly (@($One | ForEach-Object { $_ -replace '^\[a+\] ', '' }) -join "`n")
    }

    It 'comes from the script''s own id under a list parameter, and from the nearest text value otherwise, under Set-StrictMode (<Case>)' -ForEach @(
        @{ Case = 'the script has an id'; Head = 'param([string]$SubscriptionID, [string[]]$Scope, [string]$Text)'; OwnId = $true; Ids = 2; Want = @('[aaaaaaaa] list of 2', '[bbbbbbbb] text') }
        @{ Case = 'the script''s id is empty'; Head = 'param([string]$SubscriptionID, [string[]]$Scope, [string]$Text)'; OwnId = $false; Ids = 2; Want = @('list of 2', '[bbbbbbbb] text') }
        @{ Case = 'the script has no such variable'; Head = 'param([string[]]$Scope, [string]$Text)'; OwnId = $false; Ids = 1; Want = @('list of 1', '[bbbbbbbb] text') }
        @{ Case = 'an empty list'; Head = 'param([string]$SubscriptionID, [string[]]$Scope, [string]$Text)'; OwnId = $true; Ids = 0; Want = @('[aaaaaaaa] list of 0', '[bbbbbbbb] text') }
    ) {
        $Path = Join-Path $TestDrive ('caller-' + [guid]::NewGuid().ToString('N') + '.ps1')
        Set-Content -LiteralPath $Path -Encoding utf8 -Value ($Head + "`n" + $script:CallerText)
        $Arguments = @{ Scope = @(@($script:IdA, $script:IdB) | Select-Object -First $Ids); Text = $script:IdB }
        if ($OwnId) { $Arguments['SubscriptionID'] = $script:IdA }
        $Lines = @(Get-LogLine $Path $Arguments)
        ($Lines -join "`n") | Should -BeExactly ($Want -join "`n")
    }
}
