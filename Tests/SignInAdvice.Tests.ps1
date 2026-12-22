# Requires -Modules Pester
# =============================================================================
# SignInAdvice.Tests.ps1
#
# The sign-in advice a customer of Run-AllSubscriptions.ps1 reads names only
# options that command has.
#
# WHY THIS TEST EXISTS
# --------------------
# Run-AllSubscriptions.ps1 signs in with Az PowerShell as a person (a browser,
# the Windows sign-in window, or a device code with -DeviceLogin). It has no
# service principal options: a line that tells its reader to pass -appid,
# -secret or -tenant sends them to options the command refuses. The same holds
# for the lines ResourceInventory.ps1 writes while the wrapper runs it
# (-RunAllSubs). A direct run of ResourceInventory.ps1 does take a service
# principal (-Appid, -Secret, -TenantID), so its own advice may name them.
#
# The seam: the source text and the parser. No run, no Azure.
#
# Run with:
#   Invoke-Pester ./Tests/SignInAdvice.Tests.ps1 -Output Detailed
# =============================================================================

BeforeAll {
    $script:RepoRoot = Split-Path $PSScriptRoot -Parent
    $script:WrapperPath = Join-Path $script:RepoRoot 'Run-AllSubscriptions.ps1'
    $script:InventoryPath = Join-Path $script:RepoRoot 'ResourceInventory.ps1'
    $script:WrapperAst = [System.Management.Automation.Language.Parser]::ParseFile($script:WrapperPath, [ref]$null, [ref]$null)
    $script:InventoryAst = [System.Management.Automation.Language.Parser]::ParseFile($script:InventoryPath, [ref]$null, [ref]$null)

    # The text of every string in a script (single- or double-quoted).
    function Get-StringText([System.Management.Automation.Language.Ast]$Ast)
    {
        @($Ast.FindAll({ param($N) $N -is [System.Management.Automation.Language.StringConstantExpressionAst] -or $N -is [System.Management.Automation.Language.ExpandableStringExpressionAst] }, $true) | ForEach-Object { [string]$_.Value })
    }
}

Describe 'The advice of Run-AllSubscriptions.ps1' {

    It 'names no service principal option, which the wrapper does not have' {
        $Texts = @(Get-StringText $script:WrapperAst | Where-Object { $_ -match '(?i)-appid|-secret\b' })
        $Texts | Should -HaveCount 0 -Because ("these lines name an option the wrapper has not:`n" + ($Texts -join "`n"))
    }

    It 'names only options of its own param block after "pass"' {
        $Own = @($script:WrapperAst.ParamBlock.Parameters | ForEach-Object { $_.Name.VariablePath.UserPath })
        $Named = @(Get-StringText $script:WrapperAst | ForEach-Object { [regex]::Matches($_, '\bpass ((?:-[A-Za-z]+)(?:/-[A-Za-z]+)*)') } | ForEach-Object { $_.Groups[1].Value -split '/' } | ForEach-Object { $_.TrimStart('-') } | Sort-Object -Unique)
        $Named.Count | Should -BeGreaterThan 0 -Because 'the wrapper names -DeviceLogin in its sign-in advice'
        foreach ($Name in $Named) { $Own | Should -Contain $Name -Because ("'pass -{0}' names an option of Run-AllSubscriptions.ps1" -f $Name) }
    }

    It 'tells its reader how to sign in again with the wrapper''s own options where a phase was skipped for the sign-in, <Case>' -ForEach @(
        @{ Case = 'or -DeviceLogin for a device code'; DeviceLogin = $false; Expect = 'Connect-AzAccount -Tenant T, or pass -DeviceLogin to sign in with a device code' }
        @{ Case = 'and with -DeviceLogin the device code sign-in, not the switch it has'; DeviceLogin = $true; Expect = 'Connect-AzAccount -Tenant T -UseDeviceAuthentication' }
    ) {
        $How = @($script:WrapperAst.FindAll({ param($N) $N -is [System.Management.Automation.Language.AssignmentStatementAst] -and $N.Left.Extent.Text -eq '$SignInAgainHow' }, $true))
        $How | Should -HaveCount 1
        & ([scriptblock]::Create('param($DeviceLogin, $TenantID) ' + $How[0].Right.Extent.Text)) $DeviceLogin 'T' | Should -BeExactly $Expect
        # The metrics sign-in block and the FAILED (auth) banner, each with the new-run and the continue form.
        $Lines = @(Get-StringText $script:WrapperAst | Where-Object { $_ -match '^(  Sign in again|Fix: sign in again) \(\{0\}\), then ' })
        $Lines | Should -HaveCount 4
        @($Lines | Where-Object { $_.EndsWith('), then start a new run with -Fresh.', [System.StringComparison]::Ordinal) }) | Should -HaveCount 2
        # The continue form names -Resume as a reader types it: a run without -Resume starts a new run once the
        # unfinished one started more than -ResumeMaxAgeDays ago.
        @($Lines | Where-Object { $_.EndsWith('), then run the same command without -Fresh or -ResumeFailedOnly, with -Resume.', [System.StringComparison]::Ordinal) }) | Should -HaveCount 2
        @(Get-StringText $script:WrapperAst | Where-Object { $_.Contains('to sign in with a device code), then re-run', [System.StringComparison]::Ordinal) }) | Should -HaveCount 0
    }
}

Describe 'The advice ResourceInventory.ps1 writes while the wrapper runs it (-RunAllSubs)' {

    It 'names no service principal option in the -RunAllSubs branch of the reconnect' {
        $Ready = @($script:InventoryAst.FindAll({ param($N) $N -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $N.Name -eq 'Test-DataPlaneAuthReady' }, $true))
        $Ready | Should -HaveCount 1
        $Branch = @($Ready[0].FindAll({ param($N) $N -is [System.Management.Automation.Language.IfStatementAst] }, $true) | ForEach-Object { $_.Clauses } | Where-Object { $_.Item1.Extent.Text -eq '$RunAllSubs.IsPresent' })
        # The reconnect's branch, and the branch for a token check that got no answer (no reconnect is made).
        $Branch | Should -HaveCount 2
        foreach ($B in $Branch) { $B.Item2.Extent.Text | Should -Not -Match '(?i)-appid|-secret\b' }
        @($Branch | Where-Object { $_.Item2.Extent.Text -match 'Sign in again \(Connect-AzAccount' }) | Should -HaveCount 1
    }

    It 'names the direct run''s service principal options in the <Phase> SKIPPED line only on a direct run' -ForEach @(
        @{ Phase = 'Metrics' }
        @{ Phase = 'Consumption' }
    ) {
        $Calls = @($script:InventoryAst.FindAll({ param($N) $N -is [System.Management.Automation.Language.CommandAst] -and $N.GetCommandName() -eq 'Write-Log' -and $N.Extent.Text.Contains(('{0}: SKIPPED - could not establish a usable Azure context/token' -f $Phase)) }, $true))
        $Calls | Should -HaveCount 1
        $Elements = @($Calls[0].CommandElements)
        $At = [array]::FindIndex($Elements, [Predicate[object]] { param($E) $E -is [System.Management.Automation.Language.CommandParameterAst] -and $E.ParameterName -eq 'Message' })
        $At | Should -BeGreaterThan 0
        $Message = [scriptblock]::Create('param($RunAllSubs) ' + $Elements[$At + 1].Extent.Text)
        $UnderWrapper = [string](& $Message ([switch]$true))
        $Direct = [string](& $Message ([switch]$false))
        $UnderWrapper | Should -Not -Match '(?i)-appid|-secret\b' -Because $UnderWrapper
        $UnderWrapper | Should -Match 'Re-authenticate \(Connect-AzAccount\), then re-run\.'
        $Direct | Should -Match ([regex]::Escape('Re-authenticate (Connect-AzAccount) or pass -Appid/-Secret/-TenantID, then re-run.'))
    }

    It 'names the direct run''s options as its param block spells them' {
        $Own = @($script:InventoryAst.ParamBlock.Parameters | ForEach-Object { $_.Name.VariablePath.UserPath })
        foreach ($Name in 'Appid', 'Secret', 'TenantID') { $Own | Should -Contain $Name }
        @(Get-StringText $script:InventoryAst | Where-Object { $_ -match '-appid/-secret/-tenant\b' }) | Should -HaveCount 0 -Because 'ResourceInventory.ps1 has -TenantID, not -tenant'
    }
}
