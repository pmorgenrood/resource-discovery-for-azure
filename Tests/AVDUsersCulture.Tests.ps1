# Culture tests for the AVD user counts collector: it must give the same answer under tr-TR as under en-US.
# Each case runs in a new pwsh whose first statement sets the culture, so no regex or sort made earlier under
# another culture is reused. Stand-ins for Az and the tool's Write-Log print what the collector did.
# Run with: Invoke-Pester ./Tests/AVDUsersCulture.Tests.ps1 -Output Detailed
param()

BeforeAll {
    $script:Root = Split-Path $PSScriptRoot -Parent
    $script:Pwsh = (Get-Process -Id $PID).Path
    $script:SubId = '00000000-1111-2222-3333-444444444444'
    $script:Rg = "/subscriptions/$script:SubId/resourcegroups/rg-vdi"
    $script:PoolA = "$script:Rg/providers/microsoft.desktopvirtualization/hostpools/pool-a"

    # The stand-ins and the run's inputs, put before each case's own lines in the child script.
    $script:Prelude = @'
param([string]$Culture, [string]$Root)
# Invariant: the invariant culture, the only one in .NET globalization-invariant mode.
[System.Threading.Thread]::CurrentThread.CurrentCulture = [System.Globalization.CultureInfo]::GetCultureInfo($(if ($Culture -eq 'Invariant') { '' } else { $Culture }))
$ErrorActionPreference = 'Stop'
function Write-Log { param([string]$Message, [string]$Severity, [switch]$NoConsole, [switch]$ToDebugLog) [Console]::Out.WriteLine('LOG:' + $Message) }
function Get-AzContext { param() $null }
function Start-Sleep { param($Seconds, $Milliseconds) }
$global:TestRoutes = [ordered]@{}
function Invoke-AzRestMethod
{
    param($Uri, $ResourceId, $Path, $Method, $Payload)
    $Target = if ($Uri) { [string]$Uri } else { [string]$Path }
    [Console]::Out.WriteLine('CALL:' + $Target)
    foreach ($Key in $global:TestRoutes.Keys)
    {
        if ($Target.Contains($Key, [System.StringComparison]::Ordinal))
        {
            $Value = $global:TestRoutes[$Key]
            if ($Value -is [string]) { throw $Value }
            return $Value
        }
    }
    [pscustomobject]@{ StatusCode = 404; Content = '' }
}
function Get-TestResponse([int]$Code, $Body) { [pscustomobject]@{ StatusCode = $Code; Content = ($Body | ConvertTo-Json -Depth 10 -Compress) } }
function Write-TestRow($Rows) { foreach ($Row in @($Rows)) { [Console]::Out.WriteLine('ROW:' + ($Row | ConvertTo-Json -Depth 5 -Compress)) } }
$SubId = '00000000-1111-2222-3333-444444444444'
$Subs = @([pscustomobject]@{ id = $SubId; Name = 'sub-vdi-prod' })
$Rg = "/subscriptions/$SubId/resourcegroups/rg-vdi"

'@

    # Runs the lines in a new pwsh under the culture; returns its output lines. -InvariantMode starts that pwsh in
    # .NET globalization-invariant mode (DOTNET_SYSTEM_GLOBALIZATION_INVARIANT, as some slim containers set it).
    # https://learn.microsoft.com/en-us/dotnet/core/runtime-config/globalization#invariant-mode
    function Invoke-InCultureChild([string]$Culture, [string]$Lines, [switch]$InvariantMode)
    {
        $File = Join-Path $TestDrive ([guid]::NewGuid().ToString('N') + '.ps1')
        Set-Content -LiteralPath $File -Value ([string]$script:Prelude + [string]$Lines) -Encoding utf8
        $Saved = $env:DOTNET_SYSTEM_GLOBALIZATION_INVARIANT
        try
        {
            if ($InvariantMode) { $env:DOTNET_SYSTEM_GLOBALIZATION_INVARIANT = '1' }
            $Out = @(& $script:Pwsh -NoProfile -NonInteractive -File $File -Culture $Culture -Root $script:Root 2>&1 | ForEach-Object { [string]$_ })
        }
        finally { $env:DOTNET_SYSTEM_GLOBALIZATION_INVARIANT = $Saved }
        $LASTEXITCODE | Should -Be 0 -Because ([string[]]$Out -join "`n")
        , $Out
    }

    function Get-Logged([string[]]$Out) { [string[]]@($Out | Where-Object { $_.StartsWith('LOG:', [System.StringComparison]::Ordinal) } | ForEach-Object { $_.Substring(4) }) }
    function Get-Called([string[]]$Out) { [string[]]@($Out | Where-Object { $_.StartsWith('CALL:', [System.StringComparison]::Ordinal) } | ForEach-Object { $_.Substring(5) }) }
    function Get-Written([string[]]$Out) { @($Out | Where-Object { $_.StartsWith('ROW:', [System.StringComparison]::Ordinal) } | ForEach-Object { $_.Substring(4) | ConvertFrom-Json }) }

    # One AVD host pool with diagnostic settings to one workspace and a query answer. Session hosts and VMs are given
    # by name, so a case can pick names whose order or case differs by culture.
    function Get-AvdLine([string]$PoolId, [string]$HostWord = 'sessionhosts', [string[]]$VmNames = @('avd-0'), [string]$SettingsAnswer = '')
    {
        $Hosts = [string[]]@($VmNames | ForEach-Object { "[pscustomobject]@{ ID = `"$PoolId/$HostWord/$($_.ToLowerInvariant()).corp.example`"; TYPE = 'microsoft.desktopvirtualization/hostpools/sessionhosts'; properties = [pscustomobject]@{ resourceId = `"`$Rg/providers/microsoft.compute/virtualmachines/$_`" } }" }) -join "`n"
        $Vms = [string[]]@($VmNames | ForEach-Object { "[pscustomobject]@{ ID = `"`$Rg/providers/microsoft.compute/virtualmachines/$_`"; NAME = '$_'; TYPE = 'microsoft.compute/virtualmachines' }" }) -join "`n"
        $HostAnswers = [string[]]@($VmNames | ForEach-Object { ", @('SessionHost', '" + $script:PoolA + "', '$($_.ToLowerInvariant()).corp.example', 2, 1, 3)" }) -join "`n"
        $Settings = if ($SettingsAnswer) { "'$SettingsAnswer'" } else { "Get-TestResponse 200 @{ value = @(@{ name = 'to-law'; properties = @{ workspaceId = `"`$Rg/providers/microsoft.operationalinsights/workspaces/law-one`"; logs = @(@{ category = 'Connection'; enabled = `$true }) } }) }" }
        @"
`$global:TestRoutes['/diagnosticSettings'] = $Settings
`$global:TestRoutes['workspaces/law-one?api-version'] = Get-TestResponse 200 @{ properties = @{ customerId = 'aaaaaaaa-0000-0000-0000-000000000001' } }
`$global:TestRoutes['/query'] = Get-TestResponse 200 @{ tables = @(@{ name = 'PrimaryResult'; columns = @(@('Level', 'Pool', 'Host', 'MonthlyUsers', 'PeakConcurrentSessions', 'ConnectionCount') | ForEach-Object { @{ name = `$_; type = 'string' } }); rows = @(
    , @('HostPool', '$($script:PoolA)', '', 3, 2, 6)
$HostAnswers
) }) }
`$Resources = @(
[pscustomobject]@{ ID = '$PoolId'; NAME = 'pool-a'; TYPE = 'microsoft.desktopvirtualization/hostpools'; LOCATION = 'westeurope'; RESOURCEGROUP = 'rg-vdi'; subscriptionId = `$SubId; PROPERTIES = [pscustomobject]@{ hostPoolType = 'Pooled' } }
$Hosts
$Vms
)
Write-TestRow (& (Join-Path `$Root 'Services/Compute/AVDUsers.ps1') -Sub `$Subs -Resources `$Resources -Task 'Processing' -ResourceIdDictionary `$null)
"@
    }
}

Describe 'AVD user counts collector under tr-TR' {

    It 'AVD: reads a host pool id written in upper case under <Culture>' -TestCases @(@{ Culture = 'en-US' }, @{ Culture = 'tr-TR' }) {
        param($Culture)
        $Upper = $script:PoolA.ToUpperInvariant()
        $Out = Invoke-InCultureChild $Culture (Get-AvdLine -PoolId $Upper)
        @(Get-Called $Out | Where-Object { $_.Contains('/diagnosticSettings', [System.StringComparison]::Ordinal) }).Count | Should -Be 1 -Because 'the pool id is an Azure id in any letter case'
        @(Get-Logged $Out | Where-Object { $_.Contains('QueryFailed', [System.StringComparison]::Ordinal) }).Count | Should -Be 0
    }

    It 'AVD: finds the session host of an id with SESSIONHOSTS in upper case under <Culture>' -TestCases @(@{ Culture = 'en-US' }, @{ Culture = 'tr-TR' }) {
        param($Culture)
        $Out = Invoke-InCultureChild $Culture (Get-AvdLine -PoolId $script:PoolA -HostWord 'SESSIONHOSTS')
        $HostRows = @(Get-Written $Out | Where-Object { $_.Level -eq 'SessionHost' })
        $HostRows.Count | Should -Be 1
        $HostRows[0].HostId | Should -BeExactly "$script:Rg/providers/microsoft.compute/virtualmachines/avd-0"
    }

    It 'AVD: writes the session host rows in the same order under <Culture>' -TestCases @(@{ Culture = 'en-US' }, @{ Culture = 'tr-TR' }) {
        param($Culture)
        # tr-TR sorts a capital I (the capital of the dotless i) before i; the fixed order is the invariant one.
        $Out = Invoke-InCultureChild $Culture (Get-AvdLine -PoolId $script:PoolA -VmNames @('vmI2', 'vmi1'))
        $Ids = [string[]]@(Get-Written $Out | Where-Object { $_.Level -eq 'SessionHost' } | ForEach-Object { ([string]$_.HostId).Substring(([string]$_.HostId).LastIndexOf([char]'/') + 1) })
        $Ids | Should -Be @('vmi1', 'vmI2')
    }

    It 'AVD: reads an access error in upper case as NoAccess under <Culture>' -TestCases @(@{ Culture = 'en-US' }, @{ Culture = 'tr-TR' }) {
        param($Culture)
        $Out = Invoke-InCultureChild $Culture (Get-AvdLine -PoolId $script:PoolA -SettingsAnswer 'UNAUTHORIZED')
        ([string[]](Get-Logged $Out) -join "`n").Contains('host pool pool-a not read: NoAccess', [System.StringComparison]::Ordinal) | Should -BeTrue
    }

    It 'AVD: reads the host pool and writes its rows in order on a host in .NET globalization-invariant mode' {
        # In that mode only the invariant culture exists: a sort that names a culture ('iv', 'en-US') throws.
        $Mode = "try { [Console]::Out.WriteLine('MODE:' + [System.Globalization.CultureInfo]::GetCultureInfo('en-US').Name) } catch { [Console]::Out.WriteLine('MODE:invariant') }`n"
        $Out = Invoke-InCultureChild 'Invariant' ($Mode + (Get-AvdLine -PoolId $script:PoolA -VmNames @('avd-2', 'avd-1'))) -InvariantMode
        @($Out | Where-Object { $_ -ceq 'MODE:invariant' }).Count | Should -Be 1 -Because 'the child runs in globalization-invariant mode'
        @(Get-Logged $Out | Where-Object { $_.Contains('not read', [System.StringComparison]::Ordinal) }).Count | Should -Be 0
        $Rows = @(Get-Written $Out)
        @($Rows | Where-Object { $_.Level -eq 'HostPool' }).Count | Should -Be 1
        $Ids = [string[]]@($Rows | Where-Object { $_.Level -eq 'SessionHost' } | ForEach-Object { ([string]$_.HostId).Substring(([string]$_.HostId).LastIndexOf([char]'/') + 1) })
        $Ids | Should -Be @('avd-1', 'avd-2')
    }
}
