# Inventory on a host with a Turkish culture
# Run with: Invoke-Pester ./Tests/CultureInvariantKeys.Tests.ps1 -Output Detailed
#
# WHY THIS TEST EXISTS
# --------------------
# String.ToLower() follows the culture of the host. Under tr-TR (and az-Latn)
# the capital I becomes a dotless i (U+0131), not 'i'. A -ResourceGroup run
# lowercased the group's name that way, so 'RG-INFRA' became 'rg-ınfra': the
# Resource Graph query (== is case-sensitive) matched no resource and the
# report came out empty. The Resource Graph rows are lowercased too; a key such
# as subscriptionId would turn into 'subscriptionıd' and the Subscription
# column would be lost the same way.
#
# The test copies the scripts to a temp folder and runs the REAL
# ResourceInventory.ps1 in a child pwsh (Tests/Helpers/InnerRunHarness.ps1)
# against offline stand-ins, under en-US and under tr-TR, with and without
# -ResourceGroup RG-INFRA. The one disk lives in RG-INFRA. Placeholder ids
# only; no live Azure.
#
# Not run on Windows: the harness's stand-ins are written for the Unix paths.

BeforeDiscovery {
    $script:Cases = @(
        foreach ($Culture in @('en-US', 'tr-TR'))
        {
            @{ Culture = $Culture; ResourceGroup = '' }
            @{ Culture = $Culture; ResourceGroup = 'RG-INFRA' }
        }
    )
}

BeforeAll {
    $script:RepoRoot = Join-Path -Path $PSScriptRoot -ChildPath '..' | Resolve-Path | Select-Object -ExpandProperty Path
    $script:Harness = Join-Path $PSScriptRoot 'Helpers/InnerRunHarness.ps1'
    $script:WorkDir = Join-Path ([System.IO.Path]::GetTempPath()) ('CultureInvariantKeys_' + [guid]::NewGuid().ToString('N'))
    $script:Tree = Join-Path $script:WorkDir 'tree'
    New-Item -ItemType Directory -Path $script:Tree -Force | Out-Null
    foreach ($Item in @('ResourceInventory.ps1', 'Version.json', 'Functions', 'Extension', 'Services'))
    {
        Copy-Item -Path (Join-Path $script:RepoRoot $Item) -Destination $script:Tree -Recurse -Force
    }

    # One direct run; returns its exit code, console text, the VMDisk rows of
    # the Inventory JSON in its output folder and the lines of its Consumption
    # CSV. -InvariantMode starts the child pwsh in .NET globalization-invariant
    # mode (DOTNET_SYSTEM_GLOBALIZATION_INVARIANT=1, as some slim containers
    # set it), where the invariant culture is the only one; -Culture is then
    # Invariant. -SignInFirst: the run signs in itself (no -TenantID).
    # https://learn.microsoft.com/en-us/dotnet/core/runtime-config/globalization#invariant-mode
    function Invoke-CultureRun
    {
        param([string]$Culture, [string]$ResourceGroup, [switch]$InvariantMode, [switch]$SignInFirst)
        $Out = Join-Path $script:WorkDir ('out_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
        New-Item -ItemType Directory -Path $Out -Force | Out-Null
        $ArgList = @('-NoProfile', '-NonInteractive', '-File', $script:Harness, '-Tree', $script:Tree, '-Out', $Out, '-Culture', $Culture)
        if ($ResourceGroup) { $ArgList += @('-ResourceGroup', $ResourceGroup) }
        if ($SignInFirst) { $ArgList += '-SignInFirst' }
        $Saved = $env:DOTNET_SYSTEM_GLOBALIZATION_INVARIANT
        try
        {
            if ($InvariantMode) { $env:DOTNET_SYSTEM_GLOBALIZATION_INVARIANT = '1' }
            $Console = @(& pwsh @ArgList 2>&1 | ForEach-Object { [string]$_ })
            $Exit = $LASTEXITCODE
        }
        finally { $env:DOTNET_SYSTEM_GLOBALIZATION_INVARIANT = $Saved }
        $Json = @(Get-ChildItem -LiteralPath $Out -Filter 'Inventory_*.json' -File)[0]
        $Disks = if ($null -ne $Json) { @((Get-Content -LiteralPath $Json.FullName -Raw | ConvertFrom-Json).VMDisk) } else { $null }
        $Csv = @(Get-ChildItem -LiteralPath $Out -Filter 'Consumption_*.csv' -File)[0]
        $Usage = if ($null -ne $Csv) { [string[]][System.IO.File]::ReadAllLines($Csv.FullName) } else { $null }
        $Names = @(Get-ChildItem -LiteralPath $Out -Recurse -Force | ForEach-Object { $_.Name })
        return [pscustomobject]@{ Exit = $Exit; Console = ($Console -join "`n"); Disks = $Disks; Usage = $Usage; Names = $Names }
    }
}

AfterAll {
    if ($script:WorkDir -and (Test-Path -LiteralPath $script:WorkDir))
    {
        Remove-Item -LiteralPath $script:WorkDir -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Describe 'Direct run under <Culture>, -ResourceGroup ''<ResourceGroup>''' -ForEach $script:Cases -Skip:$IsWindows {
    BeforeAll {
        $script:Run = Invoke-CultureRun -Culture $Culture -ResourceGroup $ResourceGroup
    }

    It 'finishes with exit 0' {
        $script:Run.Exit | Should -Be 0 -Because $script:Run.Console
    }

    It 'lists the disk in resource group RG-INFRA' {
        @($script:Run.Disks).Count | Should -Be 1 -Because $script:Run.Console
        $script:Run.Disks[0].Name | Should -BeExactly 'disk-infra'
        $script:Run.Disks[0].ResourceGroup | Should -BeExactly 'rg-infra'
    }

    It 'keeps the Subscription column' {
        $script:Run.Disks[0].Subscription | Should -BeExactly 'Demo Subscription 1'
    }

    It 'logs the resource group in small letters with a dotted i' {
        if (-not $ResourceGroup) { Set-ItResult -Skipped -Because 'this run has no -ResourceGroup' }
        $script:Run.Console | Should -MatchExactly 'And from Resource Group: rg-infra'
        $script:Run.Console | Should -Not -MatchExactly ([string][char]0x0131)
    }
}

# A host where .NET runs in globalization-invariant mode has no culture data:
# setting a thread to en-US, or sorting with -Culture 'en-US', throws there.
Describe 'Direct run in .NET globalization-invariant mode' -Skip:$IsWindows {
    BeforeAll {
        $script:Normal = Invoke-CultureRun -Culture 'en-US'
        $script:Invariant = Invoke-CultureRun -Culture 'Invariant' -InvariantMode
        $script:SignIn = Invoke-CultureRun -Culture 'Invariant' -InvariantMode -SignInFirst
    }

    It 'runs the child with no en-US culture data (the mode took effect)' {
        $Saved = $env:DOTNET_SYSTEM_GLOBALIZATION_INVARIANT
        try
        {
            $env:DOTNET_SYSTEM_GLOBALIZATION_INVARIANT = '1'
            $Probe = @(& pwsh -NoProfile -NonInteractive -Command "try { [System.Globalization.CultureInfo]::GetCultureInfo('en-US').TwoLetterISOLanguageName } catch { 'throws' }")
        }
        finally { $env:DOTNET_SYSTEM_GLOBALIZATION_INVARIANT = $Saved }
        # 'iv' where predefined-cultures-only is turned off: en-US then holds invariant data.
        $Probe[-1] | Should -BeIn @('throws', 'iv')
    }

    It 'finishes with exit 0 and lists the disk' {
        $script:Invariant.Exit | Should -Be 0 -Because $script:Invariant.Console
        @($script:Invariant.Disks).Count | Should -Be 1 -Because $script:Invariant.Console
    }

    It 'writes the usage row in the Consumption CSV, in the same text as on an en-US host' {
        $script:Normal.Exit | Should -Be 0 -Because $script:Normal.Console
        @($script:Normal.Usage).Count | Should -Be 2 -Because 'the header and the one usage row'
        $script:Invariant.Usage | Should -Be $script:Normal.Usage -Because $script:Invariant.Console
    }

    It 'signs in itself, picks the tenant and lists the disk' {
        $script:SignIn.Exit | Should -Be 0 -Because $script:SignIn.Console
        @($script:SignIn.Disks).Count | Should -Be 1 -Because $script:SignIn.Console
    }
}

# th-TH writes dates in the Thai Buddhist calendar (2026 is 2569). The stamp in
# the names of a run's files is the Gregorian date on every host.
Describe 'Direct run under th-TH' -Skip:$IsWindows {
    BeforeAll {
        $script:Thai = Invoke-CultureRun -Culture 'th-TH'
        # DateTime.Year is the Gregorian year whatever the host's calendar.
        $script:Years = @((Get-Date).Year, ((Get-Date).Year - 1)) | ForEach-Object { [string]$_ }
    }

    It 'finishes with exit 0' {
        $script:Thai.Exit | Should -Be 0 -Because $script:Thai.Console
    }

    It 'names the report files and the zip with the Gregorian year' {
        $Stamped = @($script:Thai.Names | Where-Object { $_ -match '^(Inventory_ResourcesReport_|ResourcesReport_|ResourcesReport)(\d{17})' })
        $Stamped.Count | Should -BeGreaterThan 0 -Because ($script:Thai.Names -join ', ')
        foreach ($Name in $Stamped)
        {
            $null = $Name -match '^(Inventory_ResourcesReport_|ResourcesReport_|ResourcesReport)(\d{17})'
            $Matches[2].Substring(0, 4) | Should -BeIn $script:Years -Because $Name
        }
    }
}
