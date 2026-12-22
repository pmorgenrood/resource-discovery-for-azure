# The Diagnostics log lists only this run's failures
# Run with: Invoke-Pester ./Tests/DiagnosticsLogThisRun.Tests.ps1 -Output Detailed
#
# Run-AllSubscriptions.ps1 (and each of its stream workers) runs
# ResourceInventory.ps1 once per subscription with -RunAllSubs. The run-wide
# health lists ($Global:CollectorFailures, $Global:MetricsFailedSubs and
# $Global:ConsumptionFailedSubs) keep every subscription's entries for the
# wrapper's end of run, while each run starts its mask dictionaries again.
# A subscription's Diagnostics log, in its own zip, must list only that run's
# failures: the entries of the subscriptions before it would be scrubbed with
# a dictionary that holds none of their names. ResourceInventory.ps1 counts
# each list before the run adds to it, and the log lists only the entries
# after those counts.
#
# The run needs Azure end to end, so ResourceInventory.ps1's own statements are
# lifted from its AST and run as written: its param block, the top-level
# statements before the run starts that read or set the health lists (of the
# direct-run block, only those statements, as in RunTotalsReset.Tests.ps1), and
# the statement that writes the log. Between them a stand-in for the collection
# adds the entries a run adds and makes the run's own dictionaries.
#
# Made-up names only; no Azure.

BeforeAll {
    $script:RepoRoot = Split-Path $PSScriptRoot -Parent
    $script:CommonFile = Join-Path $script:RepoRoot 'Functions/Common.Functions.ps1'
    $script:FunctionsFile = Join-Path $script:RepoRoot 'Functions/ResourceInventory.Functions.ps1'
    . $script:CommonFile
    . $script:FunctionsFile

    $ParseErrors = $null
    $Ast = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $script:RepoRoot 'ResourceInventory.ps1'), [ref]$null, [ref]$ParseErrors)
    if ($ParseErrors) { throw ('ResourceInventory.ps1 does not parse: ' + [string]$ParseErrors[0].Message) }
    $Top = @($Ast.EndBlock.Statements)

    # The run starts here; every phase that adds to the lists runs inside it or after it.
    $RunStart = $Top | Where-Object { $_ -is [System.Management.Automation.Language.AssignmentStatementAst] -and $_.Left.Extent.Text -eq '$Global:Runtime' } | Select-Object -First 1
    if (-not $RunStart) { throw 'The run start ($Global:Runtime = Measure-Command ...) was not found at the top level of ResourceInventory.ps1.' }

    $Start = [System.Collections.Generic.List[string]]::new()
    foreach ($Statement in $Top)
    {
        if ($Statement.Extent.EndOffset -gt $RunStart.Extent.StartOffset) { break }
        if ($Statement -is [System.Management.Automation.Language.FunctionDefinitionAst] -or $Statement.Extent.Text -cnotmatch 'CollectorFailures|MetricsFailedSubs|ConsumptionFailedSubs') { continue }
        if ($Statement -is [System.Management.Automation.Language.IfStatementAst] -and $Statement.Clauses[0].Item1.Extent.Text -eq '-not $RunAllSubs.IsPresent')
        {
            # The direct-run block: its statements that read or set the lists, under its own
            # condition; its pre-flight checks need a real folder and are left out.
            $Inner = @($Statement.Clauses[0].Item2.Statements | Where-Object { $_ -is [System.Management.Automation.Language.AssignmentStatementAst] -and $_.Extent.Text -cmatch 'CollectorFailures|MetricsFailedSubs|ConsumptionFailedSubs' } | ForEach-Object { [string]$_.Extent.Text })
            [string]$Block = 'if (' + [string]$Statement.Clauses[0].Item1.Extent.Text + ")`n{"
            foreach ($Line in $Inner) { $Block += "`n" + $Line }
            $Start.Add($Block + "`n}")
            continue
        }
        $Start.Add($Statement.Extent.Text)
    }

    # The statement that counts each list at the run start (its own test below checks there is one).
    $script:Counts = @($Top | Where-Object { $_ -is [System.Management.Automation.Language.AssignmentStatementAst] -and $_.Left.Extent.Text -ceq '$script:HealthEntriesAtStart' })
    $script:CountText = if ($script:Counts.Count -eq 1) { [string]$script:Counts[0].Extent.Text } else { $null }

    # The statement that writes the log, for both kinds of run.
    $Writes = @($Top | Where-Object { $_ -isnot [System.Management.Automation.Language.FunctionDefinitionAst] -and $_.Extent.Text -cmatch 'Write-RdaShareableDiagnosticsLog' })
    if ($Writes.Count -ne 1) { throw ('Expected one top-level statement that writes the Diagnostics log in ResourceInventory.ps1, found ' + [string]$Writes.Count + '.') }

    $script:LiftedRun = Join-Path $TestDrive 'lifted-run.ps1'
    [string]$Lifted = $Ast.ParamBlock.Extent.Text
    $Lifted += "`n. '" + $script:CommonFile.Replace("'", "''") + "'"
    $Lifted += "`n. '" + $script:FunctionsFile.Replace("'", "''") + "'"
    foreach ($Line in $Start) { $Lifted += "`n" + $Line }
    $Lifted += "`n" + '& $Global:RdaTestCollect' + "`n" + [string]$Writes[0].Extent.Text + "`n" + '$DiagnosticsFile'
    [System.IO.File]::WriteAllText($script:LiftedRun, $Lifted)

    # One lifted run: $Collect stands in for the collection (it adds this run's
    # entries and makes this run's dictionaries). Returns the log's text.
    function script:Invoke-LiftedRun
    {
        param([hashtable]$Arguments, [scriptblock]$Collect)
        $Stamp = '20261203000000000' + [guid]::NewGuid().ToString('N').Substring(0, 4)
        $Folder = Join-Path $TestDrive ('run-' + $Stamp)
        New-Item -ItemType Directory -Path $Folder -Force | Out-Null
        $Global:DefaultPath = $Folder + [System.IO.Path]::DirectorySeparatorChar
        $Global:ReportName = 'ResourcesReport'
        $Global:CurrentDateTime = $Stamp
        $Global:Version = '0.0.0'
        $Global:RdaTestCollect = $Collect
        $Log = @(& $script:LiftedRun @Arguments | Where-Object { $_ -is [string] -and [System.IO.Path]::GetFileName($_).StartsWith('Diagnostics_', [System.StringComparison]::Ordinal) -and $_.EndsWith('.log', [System.StringComparison]::Ordinal) })
        $Log.Count | Should -Be 1 -Because 'the lifted run writes one Diagnostics log'
        Get-Content -LiteralPath $Log[0] -Raw
    }

    # A run's own dictionaries, as Variables and the inventory setup make them for its
    # subscription. Global: the stand-ins call it from inside the lifted run.
    function global:Set-RdaTestRunDictionaries
    {
        param([string]$SubId, [string]$Group, [string]$Name)
        $Id = '/subscriptions/' + $SubId + '/resourcegroups/' + $Group + '/providers/microsoft.compute/virtualmachines/' + $Name
        $Global:ResourceIdDictionary = @{ $Id = '/subscriptions/prod_sub-tok/resourcegroups/prod_rg-tok/providers/microsoft.compute/virtualmachines/prod_name-tok' }
        $Global:ResourceNameDictionary = @{ $Id = 'prod_name-tok' }
        $Global:ResourceResourceGroupDictionary = @{ $Id = 'prod_rg-tok' }
        $Global:ResourceSubscriptionDictionary = @{ $Id = 'prod_sub-tok' }
        $Global:TagValueDictionary = @{}
        $Global:FreeTextDictionary = @{}
    }

    function script:Get-Count
    {
        param([string]$Text, [string]$Label)
        $Line = @($Text -split "`r?`n" | Where-Object { $_.StartsWith($Label + ': ', [System.StringComparison]::Ordinal) })
        if ($Line.Count -ne 1) { throw "No '$Label' line in the log." }
        # Digits only, as the writer writes a count; no sign, space, hex or exponent.
        [int]::Parse($Line[0].Substring($Label.Length + 2), [System.Globalization.NumberStyles]::None, [System.Globalization.CultureInfo]::InvariantCulture)
    }

    $script:SubA = '00000000-0000-0000-0000-00000000000a'
    $script:SubB = '00000000-0000-0000-0000-00000000000b'

    # Subscription A's run: two collector failures, one metrics skip, one metrics
    # entry left incomplete, one VM size lookup left incomplete and three
    # consumption entries (different counts, so each list's own count is checked),
    # each naming A's made-up subscription, group and resource.
    $script:CollectA = {
        Set-RdaTestRunDictionaries -SubId '00000000-0000-0000-0000-00000000000a' -Group 'rg-alpha-fake' -Name 'vm-alpha-fake'
        # As the run's phases do before they add an entry.
        if ($null -eq $Global:CollectorFailures) { $Global:CollectorFailures = @() }
        if ($null -eq $Global:MetricsFailedSubs) { $Global:MetricsFailedSubs = @() }
        if ($null -eq $Global:ConsumptionFailedSubs) { $Global:ConsumptionFailedSubs = @() }
        $Global:CollectorFailures += [pscustomobject]@{ Id = '00000000-0000-0000-0000-00000000000a'; Module = 'VirtualMachine'; Message = 'alpha-fake-sub: rg-alpha-fake/vm-alpha-fake could not be read' }
        $Global:CollectorFailures += [pscustomobject]@{ Id = '00000000-0000-0000-0000-00000000000a'; Module = 'Disk'; Message = 'alpha-fake-sub: disk of vm-alpha-fake could not be read' }
        $Global:MetricsFailedSubs += [pscustomobject]@{ Name = 'alpha-fake-sub'; Id = '00000000-0000-0000-0000-00000000000a'; Message = 'alpha-fake-sub metrics skipped' }
        $Global:MetricsFailedSubs += [pscustomobject]@{ Name = 'alpha-fake-sub'; Id = '00000000-0000-0000-0000-00000000000a'; Message = 'alpha-fake-sub metrics of vm-alpha-fake incomplete'; Complete = $false }
        $Global:MetricsFailedSubs += [pscustomobject]@{ Name = 'alpha-fake-sub'; Id = '00000000-0000-0000-0000-00000000000a'; Message = 'alpha-fake-sub sizes in eastus not read'; Complete = $false; Source = 'VmSizes' }
        $Global:ConsumptionFailedSubs += [pscustomobject]@{ Name = 'alpha-fake-sub'; Id = '00000000-0000-0000-0000-00000000000a'; Message = 'alpha-fake-sub usage page 1 failed for rg-alpha-fake'; Complete = $false; PageAtFailure = 1; RecordsCollected = 0 }
        $Global:ConsumptionFailedSubs += [pscustomobject]@{ Name = 'alpha-fake-sub'; Id = '00000000-0000-0000-0000-00000000000a'; Message = 'alpha-fake-sub usage page 2 failed for vm-alpha-fake'; Complete = $false; PageAtFailure = 2; RecordsCollected = 5 }
        $Global:ConsumptionFailedSubs += [pscustomobject]@{ Name = '(all subscriptions)'; Id = '(auth)'; Message = 'Consumption phase skipped for alpha-fake-sub.' }
    }

    $script:SessionValues = @{}
    foreach ($Name in @('DefaultPath', 'ReportName', 'CurrentDateTime', 'Version', 'CollectorFailures', 'MetricsFailedSubs', 'ConsumptionFailedSubs', 'ConsumptionRecordCount', 'RdaTestCollect', 'ResourceIdDictionary', 'ResourceNameDictionary', 'ResourceResourceGroupDictionary', 'ResourceSubscriptionDictionary', 'TagValueDictionary', 'FreeTextDictionary'))
    {
        $script:SessionValues[$Name] = Get-Variable -Name $Name -Scope Global -ErrorAction SilentlyContinue
    }
}

AfterAll {
    Remove-Item -Path Function:\Set-RdaTestRunDictionaries -ErrorAction SilentlyContinue
    foreach ($Name in $script:SessionValues.Keys)
    {
        if ($script:SessionValues[$Name]) { Set-Variable -Name $Name -Scope Global -Value $script:SessionValues[$Name].Value }
        else { Remove-Variable -Name $Name -Scope Global -ErrorAction SilentlyContinue }
    }
}

Describe 'The Diagnostics log of each subscription of a Run-AllSubscriptions.ps1 run' {
    BeforeEach {
        # The wrapper starts its run with empty lists.
        $Global:CollectorFailures = @()
        $Global:MetricsFailedSubs = @()
        $Global:ConsumptionFailedSubs = @()
    }

    It 'lists none of subscription A''s failures in subscription B''s <Mode> log' -ForEach @(
        @{ Mode = 'masked'; Masked = $true }
        @{ Mode = 'plain'; Masked = $false }
    ) {
        $LogA = Invoke-LiftedRun -Arguments @{ TenantID = 'tenant-fake'; SubscriptionID = $script:SubA; RunAllSubs = $true; Obfuscate = $Masked } -Collect $script:CollectA
        $LogB = Invoke-LiftedRun -Arguments @{ TenantID = 'tenant-fake'; SubscriptionID = $script:SubB; RunAllSubs = $true; Obfuscate = $Masked } -Collect { Set-RdaTestRunDictionaries -SubId '00000000-0000-0000-0000-00000000000b' -Group 'rg-beta-fake' -Name 'vm-beta-fake' }

        Get-Count $LogA 'Collector failures' | Should -Be 2
        Get-Count $LogA 'Metrics auth-skipped subscriptions' | Should -Be 1
        Get-Count $LogA 'Metrics incomplete subscriptions' | Should -Be 1
        Get-Count $LogA 'VM sizes incomplete subscriptions' | Should -Be 1
        Get-Count $LogA 'Consumption failed/incomplete subscriptions' | Should -Be 3

        $LogB.IndexOf('alpha-fake', [System.StringComparison]::OrdinalIgnoreCase) | Should -Be -1
        $LogB | Should -Not -MatchExactly '\[sub '
        Get-Count $LogB 'Collector failures' | Should -Be 0
        Get-Count $LogB 'Metrics auth-skipped subscriptions' | Should -Be 0
        Get-Count $LogB 'Metrics incomplete subscriptions' | Should -Be 0
        Get-Count $LogB 'VM sizes incomplete subscriptions' | Should -Be 0
        Get-Count $LogB 'Consumption failed/incomplete subscriptions' | Should -Be 0

        # The wrapper keeps every entry for its own end of run.
        @($Global:CollectorFailures).Count | Should -Be 2
        @($Global:MetricsFailedSubs).Count | Should -Be 3
        @($Global:ConsumptionFailedSubs).Count | Should -Be 3
    }

    It 'lists subscription B''s own failures, and only those, in its <Mode> log' -ForEach @(
        @{ Mode = 'masked'; Masked = $true }
        @{ Mode = 'plain'; Masked = $false }
    ) {
        $null = Invoke-LiftedRun -Arguments @{ TenantID = 'tenant-fake'; SubscriptionID = $script:SubA; RunAllSubs = $true; Obfuscate = $Masked } -Collect $script:CollectA
        $LogB = Invoke-LiftedRun -Arguments @{ TenantID = 'tenant-fake'; SubscriptionID = $script:SubB; RunAllSubs = $true; Obfuscate = $Masked } -Collect {
            Set-RdaTestRunDictionaries -SubId '00000000-0000-0000-0000-00000000000b' -Group 'rg-beta-fake' -Name 'vm-beta-fake'
            # A collector and a label the earlier run never gives ('Network', '(unknown)'), so this run's own
            # entries are told from the earlier run's whether or not the log keeps message text.
            $Global:CollectorFailures += [pscustomobject]@{ Id = '00000000-0000-0000-0000-00000000000b'; Module = 'Network'; Message = 'second-run collector failure' }
            $Global:ConsumptionFailedSubs += [pscustomobject]@{ Name = '(subscription)'; Id = '(unknown)'; Message = 'second-run usage failure'; Complete = $false }
        }

        Get-Count $LogB 'Collector failures' | Should -Be 1
        Get-Count $LogB 'Metrics auth-skipped subscriptions' | Should -Be 0
        Get-Count $LogB 'Consumption failed/incomplete subscriptions' | Should -Be 1
        @([regex]::Matches($LogB, '(?m)^  \[sub ')).Count | Should -Be 2
        $Lines = @($LogB -split "`r?`n" | Where-Object { $_.StartsWith('  [sub ', [System.StringComparison]::Ordinal) })
        @($Lines | Where-Object { $_.Contains('] Network: ') }).Count | Should -Be 1
        @($Lines | Where-Object { $_.StartsWith('  [sub (unknown)] ', [System.StringComparison]::Ordinal) }).Count | Should -Be 1
        $LogB.IndexOf('alpha-fake', [System.StringComparison]::OrdinalIgnoreCase) | Should -Be -1
    }
}

Describe 'The Diagnostics log of a -RunAllSubs run whose lists were never set' {
    It 'lists every entry of the run (a list that is $null counts as none)' {
        $Global:CollectorFailures = $null
        $Global:MetricsFailedSubs = $null
        $Global:ConsumptionFailedSubs = $null
        $Log = Invoke-LiftedRun -Arguments @{ TenantID = 'tenant-fake'; SubscriptionID = $script:SubA; RunAllSubs = $true; Obfuscate = $true } -Collect $script:CollectA

        Get-Count $Log 'Collector failures' | Should -Be 2
        Get-Count $Log 'Metrics auth-skipped subscriptions' | Should -Be 1
        Get-Count $Log 'Metrics incomplete subscriptions' | Should -Be 1
        Get-Count $Log 'VM sizes incomplete subscriptions' | Should -Be 1
        Get-Count $Log 'Consumption failed/incomplete subscriptions' | Should -Be 3
    }
}

Describe 'The count of each health list at the run start' {
    It 'counts a list that was never set as none, and the entries that are not $null of a set list, under a caller''s Set-StrictMode' {
        $script:Counts.Count | Should -Be 1 -Because 'ResourceInventory.ps1 counts the lists in one top-level $script:HealthEntriesAtStart statement'
        $File = Join-Path $TestDrive 'count-strict.ps1'
        [System.IO.File]::WriteAllText($File, "Set-StrictMode -Version Latest`n" + $script:CountText + "`n`$script:HealthEntriesAtStart")
        foreach ($Name in 'CollectorFailures', 'MetricsFailedSubs', 'ConsumptionFailedSubs') { Remove-Variable -Name $Name -Scope Global -ErrorAction SilentlyContinue }
        $R = & $File
        $R.CollectorFailuresFrom | Should -Be 0
        $R.MetricsFailedSubsFrom | Should -Be 0
        $R.ConsumptionFailedSubsFrom | Should -Be 0
        $Global:CollectorFailures = @([pscustomobject]@{ Id = 'a' }, $null, [pscustomobject]@{ Id = 'b' })
        $Global:MetricsFailedSubs = @([pscustomobject]@{ Id = 'a' })
        $Global:ConsumptionFailedSubs = @()
        $R = & $File
        $R.CollectorFailuresFrom | Should -Be 2
        $R.MetricsFailedSubsFrom | Should -Be 1
        $R.ConsumptionFailedSubsFrom | Should -Be 0
    }
}

Describe 'The Diagnostics log of a direct ResourceInventory.ps1 run in a window that ran the tool before' {
    It 'lists only the second run''s failures' {
        $Global:CollectorFailures = $null
        $Global:MetricsFailedSubs = $null
        $Global:ConsumptionFailedSubs = $null
        $null = Invoke-LiftedRun -Arguments @{ TenantID = 'tenant-fake'; Obfuscate = $true } -Collect $script:CollectA
        $Second = Invoke-LiftedRun -Arguments @{ TenantID = 'tenant-fake'; Obfuscate = $true } -Collect {
            Set-RdaTestRunDictionaries -SubId '00000000-0000-0000-0000-00000000000b' -Group 'rg-beta-fake' -Name 'vm-beta-fake'
            # A label the earlier run never gives ('(unknown)'), so this run's own entry is told from the earlier run's.
            $Global:ConsumptionFailedSubs += [pscustomobject]@{ Name = '(subscription)'; Id = '(unknown)'; Message = 'second-run usage failure'; Complete = $false }
        }

        Get-Count $Second 'Collector failures' | Should -Be 0
        Get-Count $Second 'Metrics auth-skipped subscriptions' | Should -Be 0
        Get-Count $Second 'Metrics incomplete subscriptions' | Should -Be 0
        Get-Count $Second 'VM sizes incomplete subscriptions' | Should -Be 0
        Get-Count $Second 'Consumption failed/incomplete subscriptions' | Should -Be 1
        $Second.IndexOf('alpha-fake', [System.StringComparison]::OrdinalIgnoreCase) | Should -Be -1
        @($Second -split "`r?`n" | Where-Object { $_.StartsWith('  [sub ', [System.StringComparison]::Ordinal) }) | Should -HaveCount 1
        $Second | Should -MatchExactly '(?m)^  \[sub \(unknown\)\] '
    }
}

Describe 'Write-RdaShareableDiagnosticsLog -CollectorFailuresFrom, -MetricsFailedSubsFrom, -ConsumptionFailedSubsFrom' {
    BeforeAll {
        Set-RdaTestRunDictionaries -SubId '00000000-0000-0000-0000-00000000000b' -Group 'rg-beta-fake' -Name 'vm-beta-fake'
        $script:Out = Join-Path $TestDrive 'writer'
        New-Item -ItemType Directory -Path $script:Out -Force | Out-Null
        function script:Write-TestLog
        {
            param([hashtable]$From)
            $Stamp = [guid]::NewGuid().ToString('N').Substring(0, 8)
            $File = Write-RdaShareableDiagnosticsLog -DefaultPath ([string]$script:Out + [System.IO.Path]::DirectorySeparatorChar) -ReportName 'ResourcesReport' -RunDateTime $Stamp -Version '0.0.0' -PhaseTimings $null -Obfuscated @From
            Get-Content -LiteralPath $File -Raw
        }
    }

    BeforeEach {
        # A $null among the earlier entries: the run counts only the entries that are not $null.
        $Global:CollectorFailures = @($null, [pscustomobject]@{ Id = 'x'; Module = 'Earlier'; Message = 'earlier-collector' }, [pscustomobject]@{ Id = 'x'; Module = 'Later'; Message = 'later-collector' })
        # The later entries carry a label of their own ('(unknown)', '(auth)'), which the log writes as given
        # whether or not it keeps message text, so the test tells the later entries from the earlier ones.
        $Global:MetricsFailedSubs = @([pscustomobject]@{ Name = 'n'; Id = 'x'; Message = 'earlier-metrics' }, [pscustomobject]@{ Name = 'n'; Id = '(unknown)'; Message = 'later-metrics' })
        $Global:ConsumptionFailedSubs = @([pscustomobject]@{ Name = 'n'; Id = 'x'; Message = 'earlier-consumption' }, [pscustomobject]@{ Name = 'n'; Id = 'x'; Message = 'earlier-consumption-2' }, [pscustomobject]@{ Name = 'n'; Id = '(auth)'; Message = 'later-consumption' })
    }

    It 'skips that many entries that are not $null in each list, and lists the rest' {
        $Text = Write-TestLog @{ CollectorFailuresFrom = 1; MetricsFailedSubsFrom = 1; ConsumptionFailedSubsFrom = 2 }
        Get-Count $Text 'Collector failures' | Should -Be 1
        Get-Count $Text 'Metrics auth-skipped subscriptions' | Should -Be 1
        Get-Count $Text 'Consumption failed/incomplete subscriptions' | Should -Be 1
        $Text.IndexOf('earlier-', [System.StringComparison]::OrdinalIgnoreCase) | Should -Be -1
        $Lines = @($Text -split "`r?`n" | Where-Object { $_.StartsWith('  [sub ', [System.StringComparison]::Ordinal) })
        $Lines.Count | Should -Be 3
        @($Lines | Where-Object { $_.Contains('] Later: ') }).Count | Should -Be 1
        @($Lines | Where-Object { $_.StartsWith('  [sub (unknown)] ', [System.StringComparison]::Ordinal) }).Count | Should -Be 1
        @($Lines | Where-Object { $_.StartsWith('  [sub (auth)] ', [System.StringComparison]::Ordinal) }).Count | Should -Be 1
    }

    It 'lists every entry when the counts are not given' {
        $Text = Write-TestLog @{}
        Get-Count $Text 'Collector failures' | Should -Be 2
        Get-Count $Text 'Metrics auth-skipped subscriptions' | Should -Be 2
        Get-Count $Text 'Consumption failed/incomplete subscriptions' | Should -Be 3
    }

    It 'lists none when a count is past the end of its list' {
        $Text = Write-TestLog @{ CollectorFailuresFrom = 5; MetricsFailedSubsFrom = 5; ConsumptionFailedSubsFrom = 5 }
        Get-Count $Text 'Collector failures' | Should -Be 0
        Get-Count $Text 'Metrics auth-skipped subscriptions' | Should -Be 0
        Get-Count $Text 'Consumption failed/incomplete subscriptions' | Should -Be 0
    }
}
