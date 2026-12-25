# The commands a run prints for collecting a subscription again, or for a new
# run, carry the run's settings.
# Run with: Invoke-Pester ./Tests/RetryCommandSettings.Tests.ps1 -Output Detailed
#
# A run that continues the unfinished run stops with exit 1 when its
# -Obfuscate, -SkipMetrics, -SkipConsumption, -IncludeDisabled or
# -IncludeNetworkResources differs, so a printed command without them (the
# FAILED (consumption) and FAILED (metrics) advice, the retry-limit summary, FAILED (report missing) and FAILED (earlier
# report not carried)) stopped when run as printed, and a new run started with
# it collected with other settings. A direct ResourceInventory.ps1 run printed
# its retry command without its -ResourceGroup and settings, so the command
# collected the whole subscription, with metrics and consumption.
#
# The advice under FAILED (consumption) named -ResumeFailedOnly, which collects
# only the retry list and carries no other report into its consolidated zip;
# it names the command that continues the run instead.
#
# Pure functions of Functions/Common.Functions.ps1 and
# Functions/RunAllSubscriptions.Functions.ps1, called as the scripts call them.

BeforeAll {
    $script:RepoRoot = Split-Path $PSScriptRoot -Parent
    . (Join-Path $script:RepoRoot 'Functions/Common.Functions.ps1')
    . (Join-Path $script:RepoRoot 'Functions/RunAllSubscriptions.Functions.ps1')

    $script:Tenant = '12345678-1234-1234-1234-123456789012'
    function script:New-Settings
    {
        param([string[]]$On = @())
        Get-RunDataSettings -Obfuscate ($On -contains 'Obfuscate') -SkipMetrics ($On -contains 'SkipMetrics') -SkipConsumption ($On -contains 'SkipConsumption') -IncludeDisabled ($On -contains 'IncludeDisabled')
    }
    function script:Get-HostLines
    {
        param([scriptblock]$Block)
        # One printed line per item, also when one Write-Host prints two lines.
        @(& $Block 6>&1 | ForEach-Object { ([string]$_.MessageData) -split '\r?\n' })
    }
    $script:Entry = [pscustomobject]@{ Id = 'sub-a'; Name = 'Sub A'; Message = 'stand-in: the usage service returned an error'; Complete = $false }
    $script:Attempt = { param([int]$Count) [pscustomobject]@{ Id = 'sub-a'; Name = 'Sub A'; Attempts = $Count; Reason = 'stand-in reason' } }
}

Describe 'The settings as command text' {
    It 'gives each switch that is on, in the order of the run settings' {
        Format-RunDataSwitches -Settings (script:New-Settings) | Should -Be ''
        Format-RunDataSwitches -Settings (script:New-Settings -On 'IncludeDisabled', 'Obfuscate') | Should -Be ' -Obfuscate -IncludeDisabled'
        Format-RunDataSwitches -Settings (script:New-Settings -On 'Obfuscate', 'SkipMetrics', 'SkipConsumption', 'IncludeDisabled') | Should -Be ' -Obfuscate -SkipMetrics -SkipConsumption -IncludeDisabled'
        Format-RunDataSwitches -Settings $null | Should -Be ''
    }

    It 'a wrapper command carries <Name>' -TestCases @(
        @{ Name = 'Obfuscate' }, @{ Name = 'SkipMetrics' }, @{ Name = 'SkipConsumption' }, @{ Name = 'IncludeDisabled' }
    ) {
        $S = script:New-Settings -On $Name
        Get-WrapperRunCommand -TenantID $script:Tenant -Mode '-Fresh' -Settings $S | Should -Be ('./Run-AllSubscriptions.ps1 -TenantID {0} -Fresh -{1}' -f $script:Tenant, $Name)
        Get-WrapperRunCommand -TenantID $script:Tenant -Mode '-Resume' -Settings $S | Should -Be ('./Run-AllSubscriptions.ps1 -TenantID {0} -Resume -{1}' -f $script:Tenant, $Name)
        Get-WrapperRunCommand -TenantID $script:Tenant -Settings $S | Should -Be ('./Run-AllSubscriptions.ps1 -TenantID {0} -{1}' -f $script:Tenant, $Name)
    }
}

Describe 'The command that collects one subscription again with a direct run' {
    It 'carries <Name>' -TestCases @(
        @{ Name = 'Obfuscate' }, @{ Name = 'SkipMetrics' }, @{ Name = 'SkipConsumption' }
    ) {
        Get-DirectRunRetryCommand -TenantID $script:Tenant -SubscriptionID 'sub-a' -Settings (script:New-Settings -On $Name) | Should -Be ('./ResourceInventory.ps1 -TenantID {0} -SubscriptionID sub-a -{1}' -f $script:Tenant, $Name)
    }

    It 'carries -UseBatchMetrics, so a retry collects metrics the same way' {
        # The lines ResourceInventory.ps1 prints under FAILED (consumption) and FAILED (metrics): its own statements, from
        # the retry tenant to the metrics banner call, run with this one switch given; each banner is a stand-in that
        # keeps the advice it is given.
        $Ast = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $script:RepoRoot 'ResourceInventory.ps1'), [ref]$null, [ref]$null)
        $Found = @($Ast.FindAll({ param($N) $N -is [System.Management.Automation.Language.AssignmentStatementAst] -and $N.Left.Extent.Text -ceq '$RetryTenant' }, $true))
        $Found.Count | Should -Be 1
        $Statements = @($Found[0].Parent.Statements)
        $From = [array]::IndexOf($Statements, $Found[0])
        $To = @(0..($Statements.Count - 1) | Where-Object { $Statements[$_].Extent.Text -like 'Write-MetricsIncompleteBanner *' })[0]
        $To | Should -BeGreaterThan $From
        $Chain = @($Statements[$From..$To])
        @($Chain | Where-Object { $_.Extent.Text -like 'Write-ConsumptionFailedBanner *' }).Count | Should -Be 1
        $Assigned = @($Chain | ForEach-Object { $_.Left.VariablePath.UserPath } | Where-Object { $_ })
        $Reads = @($Chain | ForEach-Object { $_.FindAll({ param($N) $N -is [System.Management.Automation.Language.VariableExpressionAst] }, $true) } | ForEach-Object { $_.VariablePath.UserPath } | Sort-Object -Unique | Where-Object { $_ -notin $Assigned -and $_ -notin 'null', 'true', 'false', '_', 'PSItem', 'Global' -and $_ -notmatch ':' })
        $Reads | Should -Contain 'UseBatchMetrics'
        # One script block: the names the statements read are its parameters, each banner is a stand-in that gives back
        # its name and the advice it is given, and the statements follow as they stand.
        $StandIns = 'function Write-ConsumptionFailedBanner {{ param($Entries, $Advice) [pscustomobject]@{{ Banner = ''consumption''; Advice = @($Advice) }} }}; function Write-MetricsIncompleteBanner {{ param($Entries, $Advice) [pscustomobject]@{{ Banner = ''metrics''; Advice = @($Advice) }} }}'
        $Run = [scriptblock]::Create((('param({0}) ' + $StandIns + '; {1}') -f (($Reads | ForEach-Object { '${0}' -f $_ }) -join ', '), (($Chain | ForEach-Object { $_.Extent.Text }) -join "`n")))
        $Given = @{}
        foreach ($Name in $Reads) { $Given[$Name] = $(if ($Name -in 'ObfuscationDictionary', 'ResourceGroup', 'Appid', 'Service', 'OutputDirectory') { '' } else { [switch]$false }) }
        $Given['TenantID'] = $script:Tenant
        $Given['ConsumptionIncomplete'] = @([pscustomobject]@{ Id = 'sub-a' })
        # The metrics banner's statements read the run's list of subscriptions whose metrics are incomplete. After the
        # two runs the list is as it was: put back when it was there, removed when it was not.
        $ListVariable = Get-Variable -Name 'MetricsFailedSubs' -Scope Global -ErrorAction SilentlyContinue
        $ListWasSet = $null -ne $ListVariable
        $ListBefore = $null
        if ($ListWasSet) { $ListBefore = $ListVariable.Value }
        try
        {
            $Global:MetricsFailedSubs = @([pscustomobject]@{ Name = 'Sub A'; Id = 'sub-a'; Complete = $false })
            $Given['UseBatchMetrics'] = [switch]$true
            $With = @(& $Run @Given)
            $Given['UseBatchMetrics'] = [switch]$false
            $Without = @(& $Run @Given)
        }
        finally { if ($ListWasSet) { $Global:MetricsFailedSubs = $ListBefore } else { Remove-Variable -Name 'MetricsFailedSubs' -Scope Global -ErrorAction SilentlyContinue } }
        $ListAfter = Get-Variable -Name 'MetricsFailedSubs' -Scope Global -ErrorAction SilentlyContinue
        ($null -ne $ListAfter) | Should -Be $ListWasSet
        if ($ListWasSet) { [object]::ReferenceEquals($ListAfter.Value, $ListBefore) | Should -BeTrue }
        @($With | ForEach-Object { $_.Banner }) | Should -BeExactly @('consumption', 'metrics')
        @($Without | ForEach-Object { $_.Banner }) | Should -BeExactly @('consumption', 'metrics')
        foreach ($Banner in $With) { $Banner.Advice[-1] | Should -BeExactly ('  ./ResourceInventory.ps1 -TenantID {0} -SubscriptionID sub-a -UseBatchMetrics' -f $script:Tenant) -Because $Banner.Banner }
        foreach ($Banner in $Without) { $Banner.Advice[-1] | Should -BeExactly ('  ./ResourceInventory.ps1 -TenantID {0} -SubscriptionID sub-a' -f $script:Tenant) -Because $Banner.Banner }
    }

    It 'leaves out -IncludeDisabled, which ResourceInventory.ps1 does not take' {
        Get-DirectRunRetryCommand -TenantID $script:Tenant -SubscriptionID 'sub-a' -Settings (script:New-Settings -On 'IncludeDisabled', 'SkipMetrics') | Should -Be ('./ResourceInventory.ps1 -TenantID {0} -SubscriptionID sub-a -SkipMetrics' -f $script:Tenant)
    }

    It 'carries the subscription and the resource group of the run, quoted' {
        Get-DirectRunRetryCommand -TenantID $script:Tenant -SubscriptionID 'sub-a' -ResourceGroup 'rg-demo' -Settings (script:New-Settings -On 'SkipConsumption') | Should -Be ("./ResourceInventory.ps1 -TenantID {0} -SubscriptionID sub-a -ResourceGroup 'rg-demo' -SkipConsumption" -f $script:Tenant)
        Get-DirectRunRetryCommand -SubscriptionID 'sub-a' -ResourceGroup "rg(it's)" | Should -Be "./ResourceInventory.ps1 -SubscriptionID sub-a -ResourceGroup 'rg(it''s)'"
        Get-DirectRunRetryCommand -SubscriptionID 'sub-a' | Should -Be './ResourceInventory.ps1 -SubscriptionID sub-a'
    }

    It 'is the command ResourceInventory.ps1 prints under FAILED (consumption) and FAILED (metrics), with the run''s resource group and settings' {
        $Inner = Get-Content -LiteralPath (Join-Path $script:RepoRoot 'ResourceInventory.ps1') -Raw
        $Calls = [regex]::Matches($Inner, [regex]::Escape("'  ' + (Get-DirectRunRetryCommand -TenantID `$RetryTenant -SubscriptionID `$_.Id @RetryArgs)"))
        $Calls.Count | Should -Be 2
        $Inner | Should -Match ([regex]::Escape('$RetrySettings = [ordered]@{ Obfuscate = $Obfuscate.IsPresent; SkipMetrics = $SkipMetrics.IsPresent; SkipConsumption = $SkipConsumption.IsPresent; IncludeNetworkResources = $IncludeNetworkResources.IsPresent; UseBatchMetrics = $UseBatchMetrics.IsPresent; DeviceLogin = $DeviceLogin.IsPresent; UseManagedIdentity = $UseManagedIdentity.IsPresent }'))
        $Inner | Should -Match ([regex]::Escape('$RetryArgs = @{ ResourceGroup = $ResourceGroup; Settings = $RetrySettings; Appid = [string]$Appid; Service = $Service; OutputDirectory = [string]$OutputDirectory; ObfuscationDictionary = $ObfuscationDictionary }'))
    }
}

Describe 'The advice under FAILED (consumption) and FAILED (metrics)' {
    It 'names the command that continues the run and carries the other reports, with <Name>' -TestCases @(
        @{ Name = 'Obfuscate' }, @{ Name = 'SkipMetrics' }, @{ Name = 'SkipConsumption' }, @{ Name = 'IncludeDisabled' }
    ) {
        $Lines = @(Get-ConsumptionFailedAdvice -Entries @($script:Entry) -FailedAttempts @(& $script:Attempt 1) -TenantID $script:Tenant -Settings (script:New-Settings -On $Name))
        $Lines[0] | Should -Be 'On the retry list, so a run that continues this one collects Sub A again and carries the other reports into a new consolidated zip:'
        $Lines[1] | Should -Be ('  ./Run-AllSubscriptions.ps1 -TenantID {0} -Resume -{1}' -f $script:Tenant, $Name)
        ($Lines -join "`n") | Should -Not -Match 'ResumeFailedOnly'
    }

    It 'names one past the retry limit with the -Resume -RetryLimitReached command, with <Name>' -TestCases @(
        @{ Name = 'Obfuscate' }, @{ Name = 'SkipMetrics' }, @{ Name = 'SkipConsumption' }, @{ Name = 'IncludeDisabled' }
    ) {
        $Lines = @(Get-ConsumptionFailedAdvice -Entries @($script:Entry) -FailedAttempts @(& $script:Attempt 3) -TenantID $script:Tenant -Settings (script:New-Settings -On $Name))
        $Lines | Should -Contain ('  ./Run-AllSubscriptions.ps1 -TenantID {0} -Resume -RetryLimitReached -{1}' -f $script:Tenant, $Name)
        @($Lines | Where-Object { $_ -match '^\s+\./Run-AllSubscriptions\.ps1 ' }) | Should -Be @(('  ./Run-AllSubscriptions.ps1 -TenantID {0} -Resume -RetryLimitReached -{1}' -f $script:Tenant, $Name), ('  ./Run-AllSubscriptions.ps1 -TenantID {0} -Fresh -{1}' -f $script:Tenant, $Name)) -Because 'the one past the limit is named with both ways on, not with the plain -Resume command'
    }

    It 'gives the plain commands for a run with none of the settings' {
        $Lines = @(Get-ConsumptionFailedAdvice -Entries @($script:Entry) -FailedAttempts @(& $script:Attempt 1) -TenantID $script:Tenant -Settings (script:New-Settings))
        $Lines[1] | Should -Be ('  ./Run-AllSubscriptions.ps1 -TenantID {0} -Resume' -f $script:Tenant)
    }
}

Describe 'The commands of the retry-limit summary' {
    # The retry-limit texts are scope-neutral: right for a -SubscriptionID run
    # and for a run of the tenant, so none names 'every subscription' or 'the
    # completed subscriptions'.
    It 'reads right for a -SubscriptionID run: the retry-limit summary (every branch), the FAILED banners, the coverage reason and RunSummary.log hold no tenant-wide words, and the command carries the subscription' {
        $Limited = @([pscustomobject]@{ Id = 'sub-a'; Name = 'Sub A'; Attempts = 3; Reason = 'r' })
        $One = Get-RetryCommandSettings -Settings (script:New-Settings) -DeviceLogin $false -SubscriptionID 'aaaaaaaa-0000-4000-8000-000000000001'
        $Three = @('sub-a', 'sub-b', 'sub-c') | ForEach-Object { [pscustomobject]@{ Id = $_; Name = $_; Attempts = 3; Reason = 'r' } }
        $Lines = @(script:Get-HostLines { Write-RetryLimitSummary -RetryLimited $Three -TenantID $script:Tenant -NotListedIds @('sub-a') -NotReadableIds @('sub-b') -Settings $One })
        $Lines += @(Get-RunReportCoverageLines -Coverage (Get-RunReportCoverage -Visible @($Limited) -RunIds @('sub-a') -InZipIds @() -RetryLimited $Limited))
        $Lines += @(Get-ConsumptionFailedAdvice -Entries @($script:Entry) -FailedAttempts @(& $script:Attempt 3) -TenantID $script:Tenant -Settings $One)
        $Lines += @(script:Get-HostLines { Write-MissingReportBanner -MissingReports @([pscustomobject]@{ Id = 'sub-a'; Name = 'Sub A' }) -MissingReportCount 1 -RetryLimited @(& $script:Attempt 3) -TenantID $script:Tenant -Settings $One })
        # The banner's line for a missing report not past the limit, with the days after which a run without -Resume starts a new run.
        $Kept = @(script:Get-HostLines { Write-MissingReportBanner -MissingReports @([pscustomobject]@{ Id = 'sub-a'; Name = 'Sub A' }) -MissingReportCount 1 -TenantID $script:Tenant -Settings $One -MaxAgeDays 7 })
        @($Kept | Where-Object { $_ -like 'The resume state is kept. Run the same command without -Fresh or -ResumeFailedOnly, with -Resume: *' }).Count | Should -Be 1 -Because 'the line is among the texts checked'
        $Lines += $Kept
        $Lines += @(Get-RunSummaryLogContent -RetryLimited $Limited -MissingReports @([pscustomobject]@{ Id = 'sub-a'; Name = 'Sub A' }) -MissingReportCount 1 -CommandSettings $One)
        @($Lines | Where-Object { $_ -match 'retry limit reached \(failed' }) | Should -Not -BeNullOrEmpty -Because 'the coverage reason is among the texts checked'
        @($Lines | Where-Object { $_ -match 'every subscription|completed subscriptions|some subscriptions|tenants' }) | Should -BeNullOrEmpty
        $Lines | Should -Contain ('    ./Run-AllSubscriptions.ps1 -TenantID {0} -SubscriptionID aaaaaaaa-0000-4000-8000-000000000001 -Resume -RetryLimitReached' -f $script:Tenant)
    }

    It 'every command carries <Name>' -TestCases @(
        @{ Name = 'Obfuscate' }, @{ Name = 'SkipMetrics' }, @{ Name = 'SkipConsumption' }, @{ Name = 'IncludeDisabled' }
    ) {
        $S = script:New-Settings -On $Name
        $Limited = @(
            [pscustomobject]@{ Id = 'sub-a'; Name = 'Sub A'; Attempts = 3; Reason = 'r' }
            [pscustomobject]@{ Id = 'sub-b'; Name = 'Sub B'; Attempts = 3; Reason = 'r' }
            [pscustomobject]@{ Id = 'sub-c'; Name = 'Sub C'; Attempts = 3; Reason = 'r' }
        )
        $Lines = script:Get-HostLines { Write-RetryLimitSummary -RetryLimited $Limited -TenantID $script:Tenant -NotListedIds @('sub-a') -NotReadableIds @('sub-b') -Settings $S }
        $Commands = @($Lines | Where-Object { $_ -match '^\s+\./Run-AllSubscriptions\.ps1 ' } | ForEach-Object { $_.Trim() })
        $Commands | Should -Be @(
            ('./Run-AllSubscriptions.ps1 -TenantID {0} -Resume -RetryLimitReached -{1}' -f $script:Tenant, $Name)
            ('./Run-AllSubscriptions.ps1 -TenantID {0} -Resume -RetryLimitReached -{1}' -f $script:Tenant, $Name)
            ('./Run-AllSubscriptions.ps1 -TenantID {0} -Resume -RetryLimitReached -{1}' -f $script:Tenant, $Name)
        )
    }
}

Describe 'The resume state files the retry-limit summary says to delete' {
    # They are the run's own (Get-ResumeStatePath with the key Run-AllSubscriptions.ps1 makes from the tenant, the
    # -SubscriptionID and the -Service of the run), never those of another kind of run.
    It 'are the run''s own files for a run of <Case>' -ForEach @(
        @{ Case = 'the tenant'; Sub = ''; Service = @() }
        @{ Case = 'one subscription'; Sub = 'aaaaaaaa-0000-4000-8000-000000000001'; Service = @() }
        @{ Case = 'the tenant with -Service AVD'; Sub = ''; Service = @('AVD') }
        @{ Case = 'one subscription with -Service AVD,VMDisk'; Sub = 'aaaaaaaa-0000-4000-8000-000000000001'; Service = @('AVD', 'VMDisk') }
    ) {
        $S = Get-RetryCommandSettings -Settings (script:New-Settings) -DeviceLogin $false -SubscriptionID $Sub -Service $Service
        $Lines = @(script:Get-HostLines { Write-RetryLimitSummary -RetryLimited @(& $script:Attempt 3) -TenantID $script:Tenant -Settings $S })
        $Scope = Get-ResumeStateScope -Tenant $script:Tenant -SubscriptionID $Sub -Service $Service
        $File = Split-Path -Leaf (Get-ResumeStatePath -InventoryRoot $TestDrive -Tenant $Scope)
        $Streams = Split-Path -Leaf (Get-ResumeStatePath -InventoryRoot $TestDrive -Tenant $Scope -Stream '*')
        $Line = @($Lines | Where-Object { $_ -like '*To start over with an empty retry list instead*' })
        $Line.Count | Should -Be 1
        $Line[0].Contains("delete the resume state files $File and $Streams in the inventory folder", [System.StringComparison]::Ordinal) | Should -BeTrue -Because $Line[0]
        if ($Service.Count -gt 0) { $Line[0].Contains((Split-Path -Leaf (Get-ResumeStatePath -InventoryRoot $TestDrive -Tenant (Get-ResumeStateScope -Tenant $script:Tenant -SubscriptionID $Sub))), [System.StringComparison]::Ordinal) | Should -BeFalse -Because 'the files of a run of every collector are not this run''s' }
    }
}

Describe 'The -Resume -RetryLimitReached command under FAILED (report missing)' {
    It 'carries <Name> for a subscription whose missing report took it to the retry limit' -TestCases @(
        @{ Name = 'Obfuscate' }, @{ Name = 'SkipMetrics' }, @{ Name = 'SkipConsumption' }, @{ Name = 'IncludeDisabled' }
    ) {
        $Lines = script:Get-HostLines { Write-MissingReportBanner -MissingReports @([pscustomobject]@{ Id = 'sub-a'; Name = 'Sub A' }) -MissingReportCount 1 -RetryLimited @(& $script:Attempt 3) -TenantID $script:Tenant -Settings (script:New-Settings -On $Name) }
        $Lines | Should -Contain ('  ./Run-AllSubscriptions.ps1 -TenantID {0} -Resume -RetryLimitReached -{1}' -f $script:Tenant, $Name)
    }
}

Describe 'The commands under FAILED (earlier report not carried)' {
    It 'are the -Fresh run and the direct run, each with the run''s settings' {
        $Wrapper = Get-Content -LiteralPath (Join-Path $script:RepoRoot 'Run-AllSubscriptions.ps1') -Raw
        $At = $Wrapper.IndexOf('FAILED (earlier report not carried)')
        $At | Should -BeGreaterThan 0
        $Banner = $Wrapper.Substring($At, $Wrapper.IndexOf('=================================================================', $At + 40) - $At)
        $Banner | Should -Match ([regex]::Escape("Write-Host ('  ' + (Get-WrapperRunCommand -TenantID `$TenantID -Mode '-Fresh' -Settings `$RetryCommandSettings))"))
        $Banner | Should -Match ([regex]::Escape("Write-Host ('  ' + (Get-DirectRunRetryCommand -TenantID `$TenantID -SubscriptionID `$U.Id -Settings `$RetryCommandSettings))"))
        $Banner | Should -Not -Match ([regex]::Escape('./ResourceInventory.ps1 -TenantID {0}'))
    }
}

Describe 'The sign-in and output switches a printed command carries' {
    It 'a wrapper command carries -DeviceLogin when the run used it, after the run settings, and not otherwise' {
        $On = Get-RetryCommandSettings -Settings (script:New-Settings -On 'SkipMetrics') -DeviceLogin $true
        Get-WrapperRunCommand -TenantID $script:Tenant -Mode '-Resume' -Settings $On | Should -Be ('./Run-AllSubscriptions.ps1 -TenantID {0} -Resume -SkipMetrics -DeviceLogin' -f $script:Tenant)
        $Off = Get-RetryCommandSettings -Settings (script:New-Settings -On 'SkipMetrics') -DeviceLogin $false
        Get-WrapperRunCommand -TenantID $script:Tenant -Mode '-Resume' -Settings $Off | Should -Be ('./Run-AllSubscriptions.ps1 -TenantID {0} -Resume -SkipMetrics' -f $script:Tenant)
    }

    It 'leaves the run settings as they are, so the settings a continuing run must keep do not change' {
        $Settings = script:New-Settings -On 'Obfuscate'
        $null = Get-RetryCommandSettings -Settings $Settings -DeviceLogin $true
        @($Settings.Keys) | Should -Be @(Get-RunDataSettingNames)
        Format-RunDataSettings -Settings $Settings | Should -Be '-Obfuscate'
    }

    It 'the wrapper''s direct-run command carries -DeviceLogin and leaves out -IncludeDisabled' {
        $S = Get-RetryCommandSettings -Settings (script:New-Settings -On 'IncludeDisabled', 'Obfuscate') -DeviceLogin $true
        Get-DirectRunRetryCommand -TenantID $script:Tenant -SubscriptionID 'sub-a' -Settings $S | Should -Be ('./ResourceInventory.ps1 -TenantID {0} -SubscriptionID sub-a -Obfuscate -DeviceLogin' -f $script:Tenant)
    }

    It 'a direct-run command carries <Name> when the run was given it' -TestCases @(
        @{ Name = 'DeviceLogin' }, @{ Name = 'UseManagedIdentity' }
    ) {
        $S = [ordered]@{ Obfuscate = $false; SkipMetrics = $false; SkipConsumption = $false; DeviceLogin = ($Name -eq 'DeviceLogin'); UseManagedIdentity = ($Name -eq 'UseManagedIdentity') }
        Get-DirectRunRetryCommand -SubscriptionID 'sub-a' -Settings $S | Should -Be ('./ResourceInventory.ps1 -SubscriptionID sub-a -{0}' -f $Name)
    }

    It 'a direct-run command carries -Appid, -Service, -OutputDirectory and -ObfuscationDictionary, quoted, a path with a space and a quote as one value' {
        $Command = Get-DirectRunRetryCommand -SubscriptionID 'sub-a' -ResourceGroup 'rg-a' -Appid 'app-a' -Service 'Compute', 'Network' -OutputDirectory "/tmp/out dir/it's here" -ObfuscationDictionary '/tmp/dict a.json' -Settings ([ordered]@{ SkipMetrics = $true })
        $Command | Should -Be "./ResourceInventory.ps1 -TenantID (Read-Host -Prompt 'Tenant ID') -SubscriptionID sub-a -ResourceGroup 'rg-a' -Appid 'app-a' -Secret (Read-Host -AsSecureString) -Service 'Compute','Network' -OutputDirectory '/tmp/out dir/it''s here' -ObfuscationDictionary '/tmp/dict a.json' -SkipMetrics"
        # PowerShell reads the printed command back as these values.
        $Ast = [System.Management.Automation.Language.Parser]::ParseInput($Command, [ref]$null, [ref]$null)
        $Elements = @($Ast.FindAll({ $args[0] -is [System.Management.Automation.Language.CommandAst] }, $true))[0].CommandElements
        $Values = @{}
        for ($i = 1; $i -lt $Elements.Count; $i++)
        {
            # A prompt such as (Read-Host -AsSecureString) is run, not read, so it has no value here.
            if ($Elements[$i] -is [System.Management.Automation.Language.CommandParameterAst] -and $i + 1 -lt $Elements.Count -and $Elements[$i + 1] -isnot [System.Management.Automation.Language.CommandParameterAst] -and $Elements[$i + 1] -isnot [System.Management.Automation.Language.ParenExpressionAst])
            {
                $Values[$Elements[$i].ParameterName] = $Elements[$i + 1].SafeGetValue()
            }
        }
        $Values['OutputDirectory'] | Should -Be "/tmp/out dir/it's here"
        $Values['ObfuscationDictionary'] | Should -Be '/tmp/dict a.json'
        @($Values['Service']) | Should -Be @('Compute', 'Network')
        $Values['Appid'] | Should -Be 'app-a'
    }

    It 'a service principal command parses, asks for the secret when it runs and holds none, and carries the tenant' {
        $Command = Get-DirectRunRetryCommand -TenantID $script:Tenant -SubscriptionID 'sub-a' -Appid 'app-a' -Settings ([ordered]@{ SkipMetrics = $true })
        $Command | Should -Be ("./ResourceInventory.ps1 -TenantID {0} -SubscriptionID sub-a -Appid 'app-a' -Secret (Read-Host -AsSecureString) -SkipMetrics" -f $script:Tenant)
        $Errors = $null
        $Ast = [System.Management.Automation.Language.Parser]::ParseInput($Command, [ref]$null, [ref]$Errors)
        @($Errors) | Should -BeNullOrEmpty
        $Elements = @($Ast.FindAll({ $args[0] -is [System.Management.Automation.Language.CommandAst] }, $true))[0].CommandElements
        $Names = @($Elements | ForEach-Object { if ($_ -is [System.Management.Automation.Language.CommandParameterAst]) { $_.ParameterName } else { '' } })
        $At = [array]::IndexOf($Names, 'Secret')
        $At | Should -BeGreaterThan 0
        # The value of -Secret is the prompt itself, not a value.
        $Elements[$At + 1].Extent.Text | Should -BeExactly '(Read-Host -AsSecureString)'
        $Names | Should -Contain 'TenantID'
        # The tenant id is the only GUID-shaped text, so no secret or token rides along.
        @([regex]::Matches($Command, '[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}') | ForEach-Object { $_.Value }) | Should -Be @($script:Tenant)
        # Without a known tenant the command asks for it too, and still parses.
        $NoTenant = Get-DirectRunRetryCommand -SubscriptionID 'sub-a' -Appid 'app-a'
        $NoTenant | Should -BeLike "./ResourceInventory.ps1 -TenantID (Read-Host -Prompt 'Tenant ID') -SubscriptionID sub-a -Appid 'app-a' -Secret (Read-Host -AsSecureString)"
        $Errors = $null
        $null = [System.Management.Automation.Language.Parser]::ParseInput($NoTenant, [ref]$null, [ref]$Errors)
        @($Errors) | Should -BeNullOrEmpty
    }

    It 'a command without -Appid names no -Secret' {
        Get-DirectRunRetryCommand -TenantID $script:Tenant -SubscriptionID 'sub-a' -Settings ([ordered]@{ DeviceLogin = $true }) | Should -Not -Match 'Secret'
        Get-DirectRunRetryCommand -SubscriptionID 'sub-a' -Settings ([ordered]@{ UseManagedIdentity = $true }) | Should -Be './ResourceInventory.ps1 -SubscriptionID sub-a -UseManagedIdentity'
    }

    It 'a path with a <Label> single quote gives a command that parses and passes the path back unchanged' -ForEach @(
        @{ Label = 'typographic'; Quote = [string][char]0x2019 }
        @{ Label = 'plain'; Quote = "'" }
    ) {
        $Path = '/tmp/it{0}s here/out' -f $Quote
        $Command = Get-DirectRunRetryCommand -SubscriptionID 'sub-a' -OutputDirectory $Path
        $Errors = $null
        $Ast = [System.Management.Automation.Language.Parser]::ParseInput($Command, [ref]$null, [ref]$Errors)
        @($Errors) | Should -BeNullOrEmpty
        $Elements = @($Ast.FindAll({ $args[0] -is [System.Management.Automation.Language.CommandAst] }, $true))[0].CommandElements
        $At = [array]::IndexOf(@($Elements | ForEach-Object { if ($_ -is [System.Management.Automation.Language.CommandParameterAst]) { $_.ParameterName } else { '' } }), 'OutputDirectory')
        $At | Should -BeGreaterThan 0
        $Elements[$At + 1].SafeGetValue() | Should -BeExactly $Path
    }

    It 'a value not given is left out' {
        Get-DirectRunRetryCommand -SubscriptionID 'sub-a' -Appid '' -Service @() -OutputDirectory '' -ObfuscationDictionary '' | Should -Be './ResourceInventory.ps1 -SubscriptionID sub-a'
    }

    It 'never prints a secret: the builder takes no secret, certificate or token, and the direct run passes none to it' {
        @((Get-Command Get-DirectRunRetryCommand).Parameters.Keys | Where-Object { $_ -match 'Secret|Cert|Token|Password|Key' }) | Should -BeNullOrEmpty
        $Inner = Get-Content -LiteralPath (Join-Path $script:RepoRoot 'ResourceInventory.ps1') -Raw
        $At = $Inner.IndexOf('$RetryArgs = @{')
        $At | Should -BeGreaterThan 0
        $Inner.Substring($At, $Inner.IndexOf("`n", $At) - $At) | Should -Not -Match 'Secret'
    }

    It 'the wrapper prints its commands with the run settings and -DeviceLogin, and checks a continuing run against the run settings only' {
        $Wrapper = Get-Content -LiteralPath (Join-Path $script:RepoRoot 'Run-AllSubscriptions.ps1') -Raw
        $Wrapper | Should -Match ([regex]::Escape('$RetryCommandSettings = Get-RetryCommandSettings -Settings $RunDataSettings -DeviceLogin ([bool]$DeviceLogin)'))
        # How the run starts is read by Get-RunStartView, given the run settings.
        $Wrapper | Should -Match ([regex]::Escape('Get-RunStartView -InventoryRoot $InventoryRoot -ResumeStateFile $ResumeStateFile -Key $ResumeScope -Resume ([bool]$Resume) -ResumeFailedOnly ([bool]$ResumeFailedOnly) -Fresh ([bool]$Fresh) -Settings $RunDataSettings'))
        $Functions = Get-Content -LiteralPath (Join-Path $script:RepoRoot 'Functions/RunAllSubscriptions.Functions.ps1') -Raw
        $Functions | Should -Match ([regex]::Escape('$RunStart = Resolve-RunStart -Info $StoredRun -Resume $Resume -ResumeFailedOnly $ResumeFailedOnly -Fresh $Fresh -Settings $Settings'))
        @([regex]::Matches($Wrapper, '(Get-WrapperRunCommand|Get-DirectRunRetryCommand|Get-ConsumptionFailedAdvice|Write-RetryLimitSummary|Write-MissingReportBanner) [^\r\n]*-Settings \$RunDataSettings')) | Should -BeNullOrEmpty
    }
}

Describe 'The settings a run must keep, where a run whose settings cannot be checked names them' {
    BeforeAll {
        $script:KeepNow = [datetime]::new(2026, 10, 30, 12, 0, 0, [System.DateTimeKind]::Utc)
        $script:KeepSwitches = @(Get-RunDataSettingNames | ForEach-Object { '-' + $_ })
        $script:KeepInfo = {
            param([switch]$StreamOnly)
            $I = [pscustomobject]@{ Exists = -not $StreamOnly; Legacy = $true; StartedAt = $null; StartedAtProblem = 'it is not recorded'; Settings = $null; SettingsProblem = 'they are not recorded'; Window = $null; WindowProblem = 'it is not recorded'; Values = [ordered]@{} }
            if ($StreamOnly) { $I | Add-Member -NotePropertyName StreamOnly -NotePropertyValue $true -Force }
            $I
        }
    }

    It 'the warning of the <Case> run names every setting of Get-RunDataSettingNames' -ForEach @(
        @{ Case = 'stream-only'; StreamOnly = $true; ResumeFailedOnly = $false; Reason = 'stream-only' }
        @{ Case = 'stream-only -ResumeFailedOnly'; StreamOnly = $true; ResumeFailedOnly = $true; Reason = 'stream-only' }
        @{ Case = 'earlier-version'; StreamOnly = $false; ResumeFailedOnly = $false; Reason = 'legacy' }
        @{ Case = 'earlier-version -ResumeFailedOnly'; StreamOnly = $false; ResumeFailedOnly = $true; Reason = 'legacy' }
    ) {
        $D = Resolve-RunStart -Info (& $script:KeepInfo -StreamOnly:$StreamOnly) -ResumeFailedOnly $ResumeFailedOnly -Settings (Get-RunDataSettings) -Now $script:KeepNow
        $D.Reason | Should -Be $Reason
        $Warning = @($D.Lines | ForEach-Object Text | Where-Object { $_ -like '*If that run used other settings than this one*' })
        $Warning.Count | Should -Be 1
        foreach ($Name in $script:KeepSwitches) { $Warning[0] | Should -Match ('[( ]' + [regex]::Escape($Name) + '[,) ]') -Because $Warning[0] }
    }

    It 'the README names every setting of Get-RunDataSettingNames where it says which settings one zip must not mix' {
        $Line = @(Get-Content -LiteralPath (Join-Path $script:RepoRoot 'README.md') | Where-Object { $_.StartsWith('- **Settings.** ') })
        $Line.Count | Should -Be 1
        $Lead = $Line[0].Substring(0, $Line[0].IndexOf(' change what is collected'))
        foreach ($Name in $script:KeepSwitches) { $Lead | Should -Match ([regex]::Escape('`' + $Name + '`')) -Because $Lead }
    }
}

Describe 'The ways on at the end of a run when a run that continues it is not safe' {
    BeforeAll {
        $script:FreshCmd = './Run-AllSubscriptions.ps1 -TenantID t -Fresh -SkipMetrics'
        $script:FreshSettings = script:New-Settings -On 'SkipMetrics'
        # A line names a way on that continues the run; the reason a new run is named (Get-FreshOnlyReason) names
        # -ResumeFailedOnly too, so it is taken out first.
        $script:Wayless = { param([string[]]$Lines) @($Lines | Where-Object { $_.Replace((Get-FreshOnlyReason), '') -match '\./Run-AllSubscriptions\.ps1[^\n]* -Resume' -or $_ -match 'Run the same command again|run the same command again|run the same command without -Fresh or -ResumeFailedOnly, with -Resume|-ResumeFailedOnly to retry|Re-run with -Resume' }) }
    }

    It 'is not safe when the records only stream summaries hold are in no file, or when the last save of a resume state file that is there failed' {
        $File = Join-Path $TestDrive 'state.json'
        Set-Content -LiteralPath $File -Value '{}'
        Get-ContinueUnsafe -StreamRecordsUnsaved $true -ResumeStateSaveFailed $false -ResumeStateFile '' | Should -BeTrue
        Get-ContinueUnsafe -StreamRecordsUnsaved $false -ResumeStateSaveFailed $true -ResumeStateFile $File | Should -BeTrue
        Get-ContinueUnsafe -StreamRecordsUnsaved $false -ResumeStateSaveFailed $true -ResumeStateFile (Join-Path $TestDrive 'none.json') | Should -BeFalse -Because 'with no state file the next run is a new run'
        Get-ContinueUnsafe -StreamRecordsUnsaved $false -ResumeStateSaveFailed $false -ResumeStateFile $File | Should -BeFalse
    }

    It 'the FAILED (consumption) and FAILED (metrics) advice names only the -Fresh command' {
        $Lines = @(Get-ConsumptionFailedAdvice -Entries @($script:Entry) -FailedAttempts @(& $script:Attempt 1) -TenantID 't' -Settings $script:FreshSettings -FreshOnly)
        $Lines | Should -Be @(('To collect Sub A again, start a new run ({0}):' -f (Get-FreshOnlyReason)), ('  ' + $script:FreshCmd))
        @(Get-ConsumptionFailedAdvice -Entries @($script:Entry) -FailedAttempts @(& $script:Attempt 3) -TenantID 't' -Settings $script:FreshSettings -FreshOnly) | Should -Be $Lines -Because 'one past the retry limit gets the same new run'
    }

    It 'the retry-limit summary names only the -Fresh command, with -IncludeDisabled for one that is not Enabled' {
        $Limited = @([pscustomobject]@{ Id = 'sub-a'; Name = 'Sub A'; Attempts = 3; Reason = 'r' })
        $Lines = @(script:Get-HostLines { Write-RetryLimitSummary -RetryLimited $Limited -TenantID 't' -Settings $script:FreshSettings -FreshOnly })
        $Lines[-2] | Should -Be ('  To try them again, start a new run ({0}), for example:' -f (Get-FreshOnlyReason))
        $Lines[-1] | Should -Be ('    ' + $script:FreshCmd)
        @(& $script:Wayless $Lines) | Should -BeNullOrEmpty
        $Disabled = @(script:Get-HostLines { Write-RetryLimitSummary -RetryLimited $Limited -TenantID 't' -ExcludedIds @('sub-a') -Settings $script:FreshSettings -FreshOnly })
        $Disabled[-1] | Should -Be '    ./Run-AllSubscriptions.ps1 -TenantID t -Fresh -SkipMetrics -IncludeDisabled'
        @(& $script:Wayless $Disabled) | Should -BeNullOrEmpty
    }

    It 'the FAILED (report missing) banner names only the -Fresh command' {
        $Limited = @([pscustomobject]@{ Id = 'sub-b'; Name = 'Sub B'; Attempts = 3; Reason = 'r' })
        $Lines = @(script:Get-HostLines { Write-MissingReportBanner -MissingReports @([pscustomobject]@{ Name = 'Sub A'; Id = 'sub-a' }, [pscustomobject]@{ Name = 'Sub B'; Id = 'sub-b' }) -MissingReportCount 2 -RetryLimited $Limited -TenantID 't' -Settings $script:FreshSettings -FreshOnly })
        $Lines | Should -Contain ('To collect them again, start a new run ({0}):' -f (Get-FreshOnlyReason))
        $Lines | Should -Contain ('  ' + $script:FreshCmd)
        @(& $script:Wayless $Lines) | Should -BeNullOrEmpty
        @($Lines | Where-Object { $_ -like '*-RetryLimitReached*' }) | Should -BeNullOrEmpty
    }

    It 'the not-counted, not-collected and skipped-by-the-role-check lines name a new run' {
        $NotCounted = @([pscustomobject]@{ Id = 'sub-a'; Name = 'Sub A'; Attempts = 1; NotCounted = $true })
        $Line = @(script:Get-HostLines { Write-NotCountedRetrySummary -FailedAttempts $NotCounted -FreshOnly })
        $Line | Should -HaveCount 1
        $Line[0] | Should -BeLike '*each keeps its count. A new run with -Fresh (below) collects them again.'
        $Line[0] | Should -Not -BeLike '*continues this one*'
        $Lines = @(script:Get-HostLines { Write-NotCollectedSummary -NotCollected @([pscustomobject]@{ Name = 'Sub A'; Id = 'sub-a' }) -ResumeStateFile '/x/state.json' -FreshCommand $script:FreshCmd })
        $Lines[-1] | Should -Be ('Start a new run to collect them: {0}. It collects every subscription: {1}.' -f $script:FreshCmd, (Get-FreshOnlyReason))
        @(& $script:Wayless $Lines) | Should -BeNullOrEmpty
        $Decision = [pscustomobject]@{ Inaccessible = @([pscustomobject]@{ Id = 'sub-a'; Name = 'Sub A'; State = 'Unknown'; Reason = 'r' }) }
        $Lines = @(script:Get-HostLines { Write-PendingRetrySkippedSummary -FailedAttempts @([pscustomobject]@{ Id = 'sub-a'; Name = 'Sub A' }) -Decision $Decision -ReRun 'start a new run with -Fresh (below)' })
        $Lines[-1] | Should -Be '  To retry them: The role check could not finish (the reason above says why); start a new run with -Fresh (below).'
    }

    It 'RunSummary.log names only the -Fresh command, and the offline mask reads that log and writes the same one way on' {
        . (Join-Path $script:RepoRoot 'Functions/OfflineObfuscation.Functions.ps1')
        $Plain = @(Get-RunSummaryLogContent -InvocationParameters ([ordered]@{ SkipMetrics = [switch]::Present; Fresh = [switch]::Present }) -Version '1.2.3' -StartTime ([datetime]'2026-11-13 08:00:00') -EndTime ([datetime]'2026-11-13 09:00:00') -Visible 2 -Eligible 2 -Processed 2 -FailedSubscriptions @([pscustomobject]@{ Name = 'Sub A'; Id = 'sub-a' }) -RetryLimited @([pscustomobject]@{ Name = 'Sub A'; Id = 'sub-a'; Attempts = 3; Reason = 'r' }) -CommandSettings $script:FreshSettings -WorkLeft -FreshOnly)
        $Guide = { param([string[]]$Log) $At = [array]::IndexOf($Log, 'Which flag to use (this run is not complete):'); $End = $At + 1; while ($End -lt $Log.Count -and $Log[$End] -ne '') { $End++ }; , @($Log[($At + 1)..($End - 1)]) }
        $Fresh = '  Start over: ./Run-AllSubscriptions.ps1 -TenantID <tenant id> -Fresh -SkipMetrics (collects everything this run covers again: {0})' -f (Get-FreshOnlyReason)
        (& $Guide $Plain) | Should -Be @($Fresh)
        ($Plain -join "`n").Replace((Get-FreshOnlyReason), '') | Should -Not -Match '\./Run-AllSubscriptions\.ps1[^\n]* -Resume'
        $Plain | Should -Contain 'Retry limit reached (detail; to try them again, see Which flag to use above):'
        $Read = ConvertFrom-RdaRunSummaryText -Lines $Plain
        $Read.Arguments.FreshOnly | Should -BeTrue
        $RsArgs = $Read.Arguments
        $Masked = @(Get-RunSummaryLogContent @RsArgs -Obfuscated)
        (& $Guide $Masked) | Should -Be @($Fresh, '  Masked after the run: this run did not use -Obfuscate, and the command above runs it again as it ran. When it is complete, mask its consolidated zip again: ./Protect-RdaReport.ps1 -Path <AllSubscriptions_ResourcesReport_*.zip>')
        ($Masked -join "`n").Replace((Get-FreshOnlyReason), '') | Should -Not -Match '\./Run-AllSubscriptions\.ps1[^\n]* -Resume'
        # The guide a run that continues is safe for is read as before.
        $Safe = @(Get-RunSummaryLogContent -InvocationParameters ([ordered]@{ SkipMetrics = [switch]::Present }) -Version '1.2.3' -Visible 1 -Eligible 1 -Processed 1 -FailedSubscriptions @([pscustomobject]@{ Name = 'Sub A'; Id = 'sub-a' }) -CommandSettings $script:FreshSettings -WorkLeft)
        (ConvertFrom-RdaRunSummaryText -Lines $Safe).Arguments.Contains('FreshOnly') | Should -BeFalse
        (& $Guide $Safe)[0] | Should -BeLike '  Run stopped part way, or not everything done: ./Run-AllSubscriptions.ps1 -TenantID <tenant id> -Resume -SkipMetrics (it continues*'
    }

    It 'the wrapper reads it when the streams have ended and again after each later save, and gives it to every line at the end of the run that names a way on' {
        $Wrapper = Get-Content -LiteralPath (Join-Path $script:RepoRoot 'Run-AllSubscriptions.ps1') -Raw
        # One call, with this run's lists, read in three places.
        @([regex]::Matches($Wrapper, '\bGet-ContinueUnsafe ')).Count | Should -Be 1
        $Wrapper | Should -Match ([regex]::Escape('$ReadContinueUnsafe = { Get-ContinueUnsafe -StreamRecordsUnsaved $StreamRecordsUnsaved -ResumeStateSaveFailed $ResumeStateSaveFailed -ResumeStateFile $ResumeStateFile -Tenant $ResumeScope -CompletedIds $CompletedIds -Reports $CompletedReports -InventoryRoot $InventoryRoot }'))
        $Reads = @([regex]::Matches($Wrapper, '(?m)^\s*\$ContinueUnsafe = (.*)$'))
        $Reads.Count | Should -Be 3
        foreach ($R in $Reads) { $R.Groups[1].Value.TrimEnd() | Should -BeExactly '& $ReadContinueUnsafe' }
        $At = $Wrapper.IndexOf('$ContinueUnsafe = ')
        # The first read: after the streams have ended (the merge that sets $StreamRecordsUnsaved), before the first line that names a way on.
        $Wrapper.LastIndexOf('$StreamRecordsUnsaved = $true') | Should -BeLessThan $At
        $Wrapper.IndexOf('Write-Host "============== FAILED (earlier report not carried) ==============" -ForegroundColor Red') | Should -BeGreaterThan $At
        foreach ($Call in 'Write-NotCountedRetrySummary', 'Write-RetryLimitSummary', 'Write-MissingReportBanner', 'Get-ConsumptionFailedAdvice')
        {
            $Calls = @([regex]::Matches($Wrapper, ('(?m)^[^#\r\n]*\b{0} [^\r\n]*' -f [regex]::Escape($Call))) | Where-Object { $_.Index -gt $At })
            $Calls.Count | Should -BeGreaterThan 0 -Because $Call
            foreach ($C in $Calls) { $C.Value | Should -Match ([regex]::Escape('-FreshOnly:$ContinueUnsafe')) -Because $C.Value }
        }
        $Wrapper | Should -Match ([regex]::Escape('-FreshOnly:$ContinueUnsafe `'))
        $Wrapper | Should -Match ([regex]::Escape("Write-NotCollectedSummary -NotCollected `$NotCollected -ResumeStateFile `$ResumeStateFile -FreshCommand `$(if (`$ContinueUnsafe) { `$FreshCommand } else { '' })"))
        $Wrapper | Should -Match ([regex]::Escape('elseif ($ResumeStateFile -and (Test-Path -LiteralPath $ResumeStateFile -PathType Leaf) -and $GoneZips.Count -eq 0 -and -not $ContinueUnsafe)'))
        $Wrapper | Should -Match ('(?m)^    ' + [regex]::Escape('$GoneZips = @()') + '\r?\n    ' + [regex]::Escape('if (Test-Path -LiteralPath $InventoryRoot -PathType Container)')) -Because 'the banner reads the gone zips also when the inventory folder is gone'
        # Each line that names a way on: the new run when a run that continues this one is not safe, else as before.
        $Fresh = 'Write-Host ("Start a new run to retry them: {0}. It collects every subscription: {1}." -f $FreshCommand, (Get-FreshOnlyReason)) -ForegroundColor Yellow'
        @([regex]::Matches($Wrapper, [regex]::Escape($Fresh))).Count | Should -Be 2 -Because 'Subscriptions Failed and Pending Retries each name it'
        $Wrapper | Should -Match ([regex]::Escape('if ($ContinueUnsafe)') + '\r?\n\s*\{\r?\n\s*' + [regex]::Escape($Fresh))
        $Wrapper | Should -Match ([regex]::Escape('if ($RoleCheckPending.Count -gt 0 -and -not $ContinueUnsafe)'))
        $Wrapper | Should -Match ([regex]::Escape("-ReRun `$(if (`$ContinueUnsafe) { 'start a new run with -Fresh (below)' } else { 'run the same command without -Fresh or -ResumeFailedOnly, with -Resume (below)' })"))
        # Pending Retries names one way: the new run, the run that continues this one while a subscription is on no retry list or when its command is printed below, else the retry of the list.
        $Wrapper | Should -Match ([regex]::Escape(('if ($ContinueUnsafe) {{ {0} }}' -f $Fresh)) + '\r?\n(\s*#[^\n]*\n)*\s*' + [regex]::Escape('elseif ($OnNoRetryList) { Write-Host "Run the same command without -Fresh or -ResumeFailedOnly, with -Resume, to retry them and to collect the subscriptions under Not Collected or Sign-In Ran Out below that are on no retry list; one that is still without a read role is named and not collected." -ForegroundColor Yellow }') + '\r?\n\s*' + [regex]::Escape('elseif ($RoleCheckPending.Count -gt 0) { Write-Host "Run the same command without -Fresh or -ResumeFailedOnly, with -Resume, to retry them."') + '[^\r\n]*\r?\n\s*' + [regex]::Escape('elseif ($ResumeCommandBelow) { Write-Host "The command below, with -Resume, retries them too." -ForegroundColor Yellow }') + '\r?\n\s*' + [regex]::Escape('else { Write-Host "Re-run with -ResumeFailedOnly to retry them." -ForegroundColor Yellow }'))
        $Wrapper | Should -Match ([regex]::Escape('if ($ContinueUnsafe)') + '\r?\n\s*\{\r?\n\s*' + [regex]::Escape('Write-Host ("Not finished: -ResumeFailedOnly puts only the reports it collected into its consolidated zip, so the reports of {0} subscription(s) completed earlier in this run are not in it, and the resume state is kept. To get every report into one consolidated zip, start a new run ({1}):" -f $ZipOwedIds.Count, (Get-FreshOnlyReason)) -ForegroundColor Yellow') + '\r?\n\s*' + [regex]::Escape("Write-Host ('  ' + `$FreshCommand) -ForegroundColor Yellow"))
        foreach ($Pair in @(
                , @('Write-Host ("  Sign in again ({0}), then start a new run with -Fresh." -f $SignInAgainHow) -ForegroundColor Yellow', 'Write-Host ("  Sign in again ({0}), then run the same command without -Fresh or -ResumeFailedOnly, with -Resume." -f $SignInAgainHow) -ForegroundColor Yellow')
                , @('Write-Host ''  To retry, start a new run with -Fresh; investigate the error(s) above if they repeat.'' -ForegroundColor Yellow', 'Write-Host "  Re-run to retry, or investigate the error(s) above if they repeat." -ForegroundColor Yellow')
                , @('Write-Host ("  Fix that, then start a new run: {0}. It collects every subscription: {1}." -f $FreshCommand, (Get-FreshOnlyReason)) -ForegroundColor Yellow', 'Write-Host ("  Fix that and run again, or delete the resume state files {0} in the inventory folder to start over with an empty retry list." -f (Get-ResumeStateFileNames -Scope $ResumeScope)) -ForegroundColor Yellow')
                , @('Write-Host ("Start a new run to collect them: {0}. It collects every subscription: {1}." -f $FreshCommand, (Get-FreshOnlyReason)) -ForegroundColor Yellow', 'Write-Host "Re-run with -Resume to collect any subscription of that stream that did not complete." -ForegroundColor Yellow')
                , @('Write-Host ("Fix: sign in again ({0}), then start a new run with -Fresh." -f $SignInAgainHow) -ForegroundColor Red', 'Write-Host ("Fix: sign in again ({0}), then run the same command without -Fresh or -ResumeFailedOnly, with -Resume." -f $SignInAgainHow) -ForegroundColor Red')
                , @('Write-Host ''To retry, start a new run with -Fresh; investigate the error(s) above if they repeat.'' -ForegroundColor Red', 'Write-Host "Re-run to retry, or investigate the error(s) above if they repeat." -ForegroundColor Red')
            ))
        {
            @($Pair).Count | Should -Be 2
            $Wrapper | Should -Match ([regex]::Escape(('if ($ContinueUnsafe) {{ {0} }}' -f $Pair[0])) + '\r?\n\s*' + [regex]::Escape(('else {{ {0} }}' -f $Pair[1]))) -Because $Pair[1]
        }
        # No line that names a way on is left ungated: each safe text above is in the wrapper once, in its else.
        foreach ($Safe in @('), then run the same command without -Fresh or -ResumeFailedOnly, with -Resume.', 'Re-run to retry, or investigate', 'Fix that and run again', 'Re-run with -ResumeFailedOnly to retry them.', 'Re-run with -Resume to collect any subscription of that stream'))
        {
            $Lines = @($Wrapper -split '\r?\n' | Where-Object { $_.Contains($Safe) -and $_.TrimStart() -notlike '#*' })
            $Lines.Count | Should -BeGreaterThan 0 -Because $Safe
            foreach ($L in $Lines) { $L.TrimStart() | Should -BeLike 'else { *' -Because $L }
        }
        # Each save of the resume state after the first read is read again before any line is printed.
        $Saves = @([regex]::Matches($Wrapper, '(?m)^[^#\r\n]*\b(Save-CompletedSubscriptionIds|Update-ResumeStateRetryList|Set-ResumeStateRunId) ') | Where-Object { $_.Index -gt $At })
        $Saves.Count | Should -Be 2 -Because 'the earlier-report stop and the output verification save after the streams end'
        foreach ($Save in $Saves)
        {
            $Next = $Wrapper.IndexOf('$ContinueUnsafe = & $ReadContinueUnsafe', $Save.Index)
            $Next | Should -BeGreaterThan $Save.Index
            $Wrapper.Substring($Save.Index, $Next - $Save.Index) | Should -Not -Match 'Write-Host' -Because $Save.Value
        }
        # The four end paths a run that continues was named on: each names only the -Fresh command when not safe.
        $Wrapper | Should -Match ([regex]::Escape('elseif (-not $InventoryRootGone -and $ContinueUnsafe)') + '\r?\n\s*\{\r?\n\s*' + [regex]::Escape('Write-Host ("Locate the missing per-sub directory under the inventory root and inspect why its zip is absent. Then start a new run: {0}. It collects every subscription: {1}." -f $FreshCommand, (Get-FreshOnlyReason)) -ForegroundColor Yellow'))
        $Wrapper | Should -Match ([regex]::Escape('-CompletedEarlierIds @(if ($ResumeFailedOnly) { Get-ZipOwedSubscriptionIds -CompletedIds $CompletedIds -InZipIds $InZipIds }) -FreshOnly:$ContinueUnsafe'))
        $Wrapper | Should -Match ([regex]::Escape("Write-SkippedSubscriptionSummary -Decision `$AccessDecision -FreshCommand `$(if (`$ContinueUnsafe) { `$FreshCommand } else { '' }) -Reason `$(if (`$ContinueUnsafe) { Get-FreshOnlyReason } else { '' })"))
        $Wrapper | Should -Match ([regex]::Escape('if ($ContinueUnsafe) { Write-Host ("    Start a new run so the role check covers them: {0}. It collects every subscription: {1}." -f $FreshCommand, (Get-FreshOnlyReason)) -ForegroundColor Yellow }') + '\r?\n\s*' + [regex]::Escape('else { Write-Host "    Re-run for these subscriptions so the role check covers them." -ForegroundColor Yellow }'))
        $Wrapper | Should -Match ([regex]::Escape('if ($UncarriedStateSaved -and $ContinueUnsafe)'))
        # The undetermined line of the diagnostics log, too.
        $Wrapper.Contains('$EmptyDiag += ("UNDETERMINED   {0} ({1}) - not covered by this run''s up-front role check; {2}" -f $e.Name, $e.Id, $(if ($ContinueUnsafe) { ''start a new run with -Fresh for it'' } else { ''re-run for it'' }))') | Should -BeTrue
        foreach ($Safe in @('Re-running with -Resume to re-collect any unprocessed/missing subscription.', 'Re-run for these subscriptions so the role check covers them.', 'They are back on the retry list, so the next run of the same command collects them again.'))
        {
            @($Wrapper -split '\r?\n' | Where-Object { $_.Contains($Safe) }).Count | Should -Be 1 -Because $Safe
        }
    }

    It 'a sequential run whose last save failed after the write-ahead record was read back is safe to continue; any other earlier file is not' {
        $Root = Join-Path $TestDrive ('safe-' + [guid]::NewGuid().ToString('N').Substring(0, 6))
        New-Item -ItemType Directory -Path $Root -Force | Out-Null
        $File = Join-Path $Root '.resume-state-e3b98a4da31a.json'
        $Rec = { param($Id, $Zip) [pscustomobject]@{ Id = $Id; Name = $Id; Zip = $Zip; Obfuscated = $false } }
        $Write = { param($Ids, $Reports, $Failed) [pscustomobject]@{ TenantID = 't'; CompletedSubscriptionIds = @($Ids); CompletedReports = @($Reports); FailedAttempts = @($Failed) } | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $File -Encoding utf8 -Force }
        $Ask = { Get-ContinueUnsafe -StreamRecordsUnsaved $false -ResumeStateSaveFailed $true -ResumeStateFile $File -Tenant 't' -CompletedIds @('sub-a', 'sub-c') -Reports @((& $Rec 'sub-a' 'A/a.zip'), (& $Rec 'sub-c' 'C/c.zip')) -InventoryRoot $Root }
        # The write-ahead record of Sub C: Sub A completed with its report, Sub C on the retry list, not completed.
        & $Write @('sub-a') @(& $Rec 'sub-a' 'A/a.zip') @([pscustomobject]@{ Id = 'sub-c'; Name = 'Sub C'; Attempts = 1; Reason = 'its collection started and no result was saved' })
        & $Ask | Should -BeFalse
        # The file lists one this run did not complete, an earlier report of one it did, or one of them past the retry limit.
        & $Write @('sub-a', 'sub-b') @(& $Rec 'sub-a' 'A/a.zip') @()
        & $Ask | Should -BeTrue
        & $Write @('sub-a') @(& $Rec 'sub-a' 'A/old.zip') @()
        & $Ask | Should -BeTrue
        & $Write @('sub-a') @(& $Rec 'sub-a' 'A/a.zip') @([pscustomobject]@{ Id = 'sub-c'; Name = 'Sub C'; Attempts = 3; Reason = 'r' })
        & $Ask | Should -BeTrue
        # A per-stream state file a run that continues would fold in, another key, or a file that cannot be read.
        & $Write @('sub-a') @(& $Rec 'sub-a' 'A/a.zip') @()
        & $Ask | Should -BeFalse
        Set-Content -LiteralPath (Join-Path $Root '.resume-state-e3b98a4da31a-stream-0.json') -Value '{}' -Force
        & $Ask | Should -BeTrue
        Remove-Item -LiteralPath (Join-Path $Root '.resume-state-e3b98a4da31a-stream-0.json') -Force
        (Get-Content -LiteralPath $File -Raw).Replace('"TenantID": "t"', '"TenantID": "u"') | Set-Content -LiteralPath $File -Force
        & $Ask | Should -BeTrue
        Set-Content -LiteralPath $File -Value '{"TenantID": "t", "CompletedSubscriptionIds": [' -Force
        & $Ask | Should -BeTrue
        # Records in no file are never safe, and a save that did not fail needs no check.
        & $Write @('sub-a') @(& $Rec 'sub-a' 'A/a.zip') @()
        Get-ContinueUnsafe -StreamRecordsUnsaved $true -ResumeStateSaveFailed $true -ResumeStateFile $File -Tenant 't' -CompletedIds @('sub-a') -Reports @(& $Rec 'sub-a' 'A/a.zip') -InventoryRoot $Root | Should -BeTrue
        Get-ContinueUnsafe -StreamRecordsUnsaved $false -ResumeStateSaveFailed $false -ResumeStateFile $File -Tenant 't' -CompletedIds @() -InventoryRoot $Root | Should -BeFalse
    }

    It 'the reason a new run is named says a run that continues can carry an earlier report, and -ResumeFailedOnly can leave one out' {
        $Why = Get-FreshOnlyReason
        $Why | Should -BeExactly "the resume state on disk may not hold this run's records, so a run that continues it can skip one of them and carry its earlier report, and -ResumeFailedOnly can leave one of them out"
        $Why | Should -Not -Match 'or -ResumeFailedOnly, can skip'
    }

    It 'the retry-limit summary names what to fix first for one not listed or not readable, then the -Fresh command' {
        $Limited = @([pscustomobject]@{ Id = 'sub-a'; Name = 'Sub A'; Attempts = 3; Reason = 'r' }, [pscustomobject]@{ Id = 'sub-b'; Name = 'Sub B'; Attempts = 3; Reason = 'r' })
        $Lines = @(script:Get-HostLines { Write-RetryLimitSummary -RetryLimited $Limited -TenantID 't' -NotListedIds @('sub-a') -NotReadableIds @('sub-b') -Settings $script:FreshSettings -FreshOnly })
        $Lines | Should -Contain "  Sub A is not in the subscription list, which came back with warnings or errors (printed at the start of the run). Fix those until 'Get-AzSubscription -TenantId t' lists the tenant without them, then start the new run below."
        $Lines | Should -Contain '  Sub B was skipped by the access check at the start of this run (the reason and the fix are printed there). Fix that first: the new run below skips it too until the check passes.'
        $Lines[-2] | Should -Be ('  To try them again, start a new run ({0}), for example:' -f (Get-FreshOnlyReason))
        $Lines[-1] | Should -Be ('    ' + $script:FreshCmd)
        @(& $script:Wayless $Lines) | Should -BeNullOrEmpty
        @($Lines | Where-Object { $_ -like '*-RetryLimitReached*' -and $_ -notlike 'Retry Limit Reached:*' }) | Should -BeNullOrEmpty
    }

    It 'the coverage reasons name only the -Fresh command, keeping the first words the offline mask reads' {
        # Ids as GUIDs, as the offline mask reads a coverage entry by its id.
        $Id = @{}; foreach ($L in 'a', 'b', 'c', 'd') { $Id[$L] = [guid]::new(('0' * 31) + $L).ToString() }
        $Visible = @('a', 'b', 'c', 'd' | ForEach-Object { [pscustomobject]@{ Id = $Id[$_]; Name = ('Sub ' + $_.ToUpper()); State = 'Enabled' } })
        $Limited = @([pscustomobject]@{ Id = $Id['a']; Name = 'Sub A'; Attempts = 3; Reason = 'r' })
        $Args1 = @{ Visible = $Visible; RunIds = @($Id['a'], $Id['b'], $Id['c'], $Id['d']); InZipIds = @(); MissingReports = @([pscustomobject]@{ Name = 'Sub B'; Id = $Id['b'] }); MissingReportCount = 1; RetryLimited = $Limited; FailedAttempts = $Limited; CompletedEarlierIds = @($Id['c']) }
        $Fresh = @((Get-RunReportCoverage @Args1 -FreshOnly).WithoutReport)
        $Safe = @((Get-RunReportCoverage @Args1).WithoutReport)
        @($Fresh | ForEach-Object Kind) | Should -Be @($Safe | ForEach-Object Kind)
        ($Fresh | Where-Object Id -EQ $Id['a']).Reason | Should -BeExactly 'retry limit reached (failed 3 runs in a row; to try it again, start a new run with -Fresh)'
        ($Fresh | Where-Object Id -EQ $Id['b']).Reason | Should -BeExactly 'report missing (collected, but its report zip was not written or is gone; a new run with -Fresh collects it)'
        ($Fresh | Where-Object Id -EQ $Id['c']).Reason | Should -BeExactly 'completed earlier in the run; -ResumeFailedOnly does not carry its report, and a run that continues this one is not safe, so a new run with -Fresh collects it again'
        ($Fresh | Where-Object Id -EQ $Id['d']).Reason | Should -BeExactly 'not collected by this run (for example an interrupted run; a new run with -Fresh collects it)'
        foreach ($F in $Fresh) { $F.Reason | Should -Not -Match '-Resume\b|run the same command|puts it into a new consolidated zip|the next run' -Because $F.Reason }
        ($Safe | Where-Object Id -EQ $Id['a']).Reason | Should -BeLike '*run the same command without -Fresh or -ResumeFailedOnly, with -Resume and -RetryLimitReached*'
        # The offline mask reads each kind back by its first words.
        . (Join-Path $script:RepoRoot 'Functions/OfflineObfuscation.Functions.ps1')
        $Lines = @(Get-RunSummaryLogContent -InvocationParameters ([ordered]@{ Fresh = [switch]::Present; SkipMetrics = [switch]::Present }) -Version '1.2.3' -Visible 4 -Eligible 4 -Processed 4 -CoverageLines @(Get-RunReportCoverageLines -Coverage (Get-RunReportCoverage @Args1 -FreshOnly)) -RetryLimited $Limited -MissingReports $Args1.MissingReports -MissingReportCount 1 -CommandSettings $script:FreshSettings -WorkLeft -FreshOnly)
        @((ConvertFrom-RdaRunSummaryText -Lines $Lines).CoverageLines | Select-Object -Skip 2) | Should -Be @('  - 1 completed earlier in the run', '  - 1 not collected', '  - 1 report missing', '  - 1 retry limit reached')
    }

    It 'the role-check skip summary names the -Fresh command when given one, and re-run otherwise' {
        $Decision = [pscustomobject]@{ Inaccessible = @([pscustomobject]@{ Id = 'sub-a'; Name = 'Sub A'; State = 'NoAccess'; Reason = 'no read role' }) }
        $Lines = @(script:Get-HostLines { Write-SkippedSubscriptionSummary -Decision $Decision -FreshCommand $script:FreshCmd -Reason (Get-FreshOnlyReason) })
        $Lines[-1] | Should -Be ('  To include them, fix the access as the start of the run says, then start a new run (not the run the start names): {0}. It collects every subscription: {1}.' -f $script:FreshCmd, (Get-FreshOnlyReason))
        @(script:Get-HostLines { Write-SkippedSubscriptionSummary -Decision $Decision })[-1] | Should -Be '  To include them, fix the access as the start of the run says, then re-run.'
    }

    It 'the README and the offline mask guide describe the fresh-only guide: one -Fresh line, with its reason' {
        $Readme = Get-Content -LiteralPath (Join-Path $script:RepoRoot 'README.md') -Raw
        $Readme.Contains('When a run that continues this one is not safe (a save of the resume state did not reach the disk and the state file there can list a subscription this run did not complete, or with another report than this run''s, or one this run completed that is past the retry limit, or a per-stream state file is on disk for a run that continues to fold in; or records of this run are in no file), the guide holds one line instead: the `-Fresh` command, with the reason (a run that continues it can skip a subscription and carry its earlier report, and `-ResumeFailedOnly` can leave one out).', [System.StringComparison]::Ordinal) | Should -BeTrue
        # The exit code 2 row: the banner names -Fresh, or the run that continues when the file holds an earlier save of this run.
        $Readme.Contains('once the cause is fixed, start a new run with `-Fresh`, which collects every subscription; when the file holds an earlier save of the run that lists as completed only subscriptions the run completed, with their reports, none of them past the retry limit, and no per-stream state file is on disk, as after a failed save in a sequential run, the banner says to run the same command with `-Resume`, which continues the run at any age, instead)', [System.StringComparison]::Ordinal) | Should -BeTrue
        $Doc = (Get-Content -LiteralPath (Join-Path $script:RepoRoot 'docs/offline-obfuscate.md') -Raw) -replace '\s+', ' '
        $Doc.Contains('A guide that holds only the `-Fresh` command (the run said a run that continues it is not safe) keeps that one command, which starts a new run of the plain run''s settings rather than continuing it, and its last line says the command runs that run again as it ran.', [System.StringComparison]::Ordinal) | Should -BeTrue
        # As the writer does.
        $Masked = @(Get-RunSummaryLogContent -InvocationParameters ([ordered]@{ SkipMetrics = [switch]::Present }) -Version '1.2.3' -Visible 1 -Eligible 1 -Processed 1 -FailedSubscriptions @([pscustomobject]@{ Name = 'Sub A'; Id = 'sub-a' }) -CommandSettings $script:FreshSettings -WorkLeft -FreshOnly -Obfuscated)
        $At = [array]::IndexOf($Masked, 'Which flag to use (this run is not complete):')
        @($Masked[($At + 1)..($At + 2)]) | Should -Be @(('  Start over: ./Run-AllSubscriptions.ps1 -TenantID <tenant id> -Fresh -SkipMetrics (collects everything this run covers again: {0})' -f (Get-FreshOnlyReason)), '  Masked after the run: this run did not use -Obfuscate, and the command above runs it again as it ran. When it is complete, mask its consolidated zip again: ./Protect-RdaReport.ps1 -Path <AllSubscriptions_ResourcesReport_*.zip>')
    }
}
