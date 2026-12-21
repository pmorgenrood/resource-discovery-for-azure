# Requires -Modules Pester
# =============================================================================
# BoundedContextSwitch.Tests.ps1
#
# The switch of the Azure context to each subscription before its usage is read
# (ResourceInventory.ps1), run with a time limit (Invoke-RdaBoundedCommand
# -ChangesProcessContext).
#
# WHY THIS TEST EXISTS
# --------------------
# Set-AzContext -Subscription asks Azure for the subscription, so on a dead
# connection it could block the run for good. A bounded call runs the cmdlet in
# another runspace of this process. The Az profile is one per process, so a
# switch made there is the context this runspace reads after it, but only when
# the cmdlet is not handed this runspace's context as -DefaultProfile: with it,
# the switch changes that copy, the check after the switch fails, and the
# subscription's usage is skipped. These tests prove, with the real Az.Accounts
# module and two made-up contexts (no Azure call, context autosave off for this
# process), that the bounded switch is the context this runspace reads, and
# that ResourceInventory.ps1 switches that way.
#
# A switch to a tenant (Switch-RdaProcessTenant) that ran out of its time limit
# is left running and can still land after the caller has read the context.
# These tests prove, with a call left running in another runspace as that
# switch, that Switch-RdaProcessTenant waits for it to end before it returns,
# and that when it has not ended in the time given it says the switch can still
# move the context.
#
# Run with:
#   Invoke-Pester ./Tests/BoundedContextSwitch.Tests.ps1 -Output Detailed
# =============================================================================

BeforeAll {
    $script:RepoRoot = Split-Path $PSScriptRoot -Parent
    . (Join-Path (Split-Path $PSScriptRoot -Parent) 'Functions/Common.Functions.ps1')
    $script:HasAz = $null -ne (Get-Module -ListAvailable -Name Az.Accounts)
    if ($script:HasAz)
    {
        Import-Module Az.Accounts -ErrorAction Stop
        # Nothing this test sets is written to the user's saved contexts.
        $null = Disable-AzContextAutosave -Scope Process
        $script:Before = Get-AzContext -ErrorAction SilentlyContinue
        function script:New-MadeUpContext([string]$Sub, [string]$Name)
        {
            $Env = [Microsoft.Azure.Commands.Common.Authentication.Abstractions.AzureEnvironment]::PublicEnvironments['AzureCloud']
            $Account = [Microsoft.Azure.Commands.Common.Authentication.Abstractions.AzureAccount]::new()
            $Account.Id = 'switch-test@example.com'
            $Account.Type = 'User'
            $Subscription = [Microsoft.Azure.Commands.Common.Authentication.Abstractions.AzureSubscription]::new()
            $Subscription.Id = $Sub
            $Subscription.Name = $Name
            $Subscription.State = 'Enabled'
            $Tenant = [Microsoft.Azure.Commands.Common.Authentication.Abstractions.AzureTenant]::new()
            $Tenant.Id = 'aaaaaaaa-0000-0000-0000-000000000001'
            [Microsoft.Azure.Commands.Profile.Models.Core.PSAzureContext]::new([Microsoft.Azure.Commands.Common.Authentication.Abstractions.AzureContext]::new($Subscription, $Account, $Env, $Tenant))
        }
        $script:A = New-MadeUpContext '11111111-0000-0000-0000-00000000000a' 'switch-test-a'
        $script:B = New-MadeUpContext '22222222-0000-0000-0000-00000000000b' 'switch-test-b'
    }
}

AfterAll {
    if ($script:HasAz -and $null -ne $script:Before) { $null = Set-AzContext -Context $script:Before -Scope Process -ErrorAction SilentlyContinue }
}

Describe 'A context switch run with a time limit' {

    BeforeEach {
        if (-not $script:HasAz) { return }
        $null = Set-AzContext -Context $script:A -Scope Process -ErrorAction Stop
    }

    It 'is the context this runspace reads after it, with -ChangesProcessContext' {
        if (-not $script:HasAz) { Set-ItResult -Skipped -Because 'Az.Accounts is not installed here'; return }
        (Get-AzContext).Subscription.Id | Should -Be '11111111-0000-0000-0000-00000000000a'
        $null = Invoke-RdaBoundedCommand -CommandName 'Set-AzContext' -Parameters @{ Context = $script:B; Scope = 'Process' } -TimeoutSeconds 60 -ChangesProcessContext
        (Get-AzContext).Subscription.Id | Should -Be '22222222-0000-0000-0000-00000000000b'
    }

    It 'changes only its own copy when handed this runspace''s context (why the switch exists)' {
        if (-not $script:HasAz) { Set-ItResult -Skipped -Because 'Az.Accounts is not installed here'; return }
        $null = Invoke-RdaBoundedCommand -CommandName 'Set-AzContext' -Parameters @{ Context = $script:B; Scope = 'Process' } -TimeoutSeconds 60
        (Get-AzContext).Subscription.Id | Should -Be '11111111-0000-0000-0000-00000000000a'
    }
}

Describe 'A switch to a tenant that was given up on its time limit (Switch-RdaProcessTenant)' {

    BeforeEach {
        Mock Write-Log { }
        $script:Left = [System.Collections.Generic.List[powershell]]::new()
        # Stands for a switch given up on its time limit: a call left running in another
        # runspace for the given milliseconds, in the list of given-up calls, and the
        # error of the time limit.
        $script:GiveUp = {
            param([int]$RunsMilliseconds)
            $Ps = [powershell]::Create()
            $null = $Ps.AddScript(('[System.Threading.Thread]::Sleep({0})' -f $RunsMilliseconds))
            $null = $Ps.BeginInvoke()
            $script:Left.Add($Ps)
            (Get-RdaAbandonedCallQueue -Kind Runspace).Enqueue($Ps)
            $Timeout = [System.TimeoutException]::new('Set-AzContext did not answer within 120 s')
            $Timeout.Data['RdaBoundedTimeout'] = $true
            $Timeout.Data['RdaBoundedTimeoutSeconds'] = 120
            throw $Timeout
        }
    }

    AfterEach {
        foreach ($Ps in $script:Left) { try { $Ps.Stop() } catch { $null = $_ }; $Ps.Dispose() }
    }

    It 'waits for the switch it gave up to end before it returns, so the caller reads the context that switch left' {
        Mock Invoke-RdaBoundedAzCall { & $script:GiveUp 1500 }
        $Clock = [System.Diagnostics.Stopwatch]::StartNew()
        Switch-RdaProcessTenant -Tenant 'aaaaaaaa-0000-0000-0000-000000000001'
        $Clock.Elapsed.TotalSeconds | Should -BeLessThan 60
        [string]$script:Left[0].InvocationStateInfo.State | Should -Be 'Completed'
        Should -Invoke Write-Log -Times 1 -Exactly -ParameterFilter { ([string]$Message).StartsWith('Could not switch this process to tenant aaaaaaaa-0000-0000-0000-000000000001: ', [System.StringComparison]::Ordinal) }
        Should -Invoke Write-Log -Times 0 -Exactly -ParameterFilter { ([string]$Message).StartsWith('A switch to tenant', [System.StringComparison]::Ordinal) }
    }

    It 'returns once the time it was given is over, and says the switch can still move the context, when that switch has not ended' {
        Mock Invoke-RdaBoundedAzCall { & $script:GiveUp 60000 }
        $Clock = [System.Diagnostics.Stopwatch]::StartNew()
        Switch-RdaProcessTenant -Tenant 'aaaaaaaa-0000-0000-0000-000000000001' -SettleSeconds 1
        $Clock.Elapsed.TotalSeconds | Should -BeGreaterOrEqual 1
        $Clock.Elapsed.TotalSeconds | Should -BeLessThan 20
        Should -Invoke Write-Log -Times 1 -Exactly -ParameterFilter { [string]$Message -ceq 'A switch to tenant aaaaaaaa-0000-0000-0000-000000000001 that was given up was still running 1 s later; it can still move this process to that tenant, so each usage page is read only after a check of the context.' }
    }

    It 'waits for nothing when the switch failed and left no call running' {
        Mock Invoke-RdaBoundedAzCall { throw [System.InvalidOperationException]::new('stand-in: the switch was refused') }
        $Clock = [System.Diagnostics.Stopwatch]::StartNew()
        Switch-RdaProcessTenant -Tenant 'aaaaaaaa-0000-0000-0000-000000000001'
        $Clock.Elapsed.TotalSeconds | Should -BeLessThan 5
        Should -Invoke Write-Log -Times 1 -Exactly -ParameterFilter { [string]$Message -ceq 'Could not switch this process to tenant aaaaaaaa-0000-0000-0000-000000000001: stand-in: the switch was refused' }
        Should -Invoke Write-Log -Times 0 -Exactly -ParameterFilter { ([string]$Message).StartsWith('A switch to tenant', [System.StringComparison]::Ordinal) }
    }
}

Describe 'The usage phase''s switch to each subscription' {

    It 'goes through Invoke-RdaBoundedCommand with -ChangesProcessContext, and no plain Set-AzContext -Subscription is left' {
        $Ast = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $script:RepoRoot 'ResourceInventory.ps1'), [ref]$null, [ref]$null)
        $Calls = @($Ast.FindAll({ param($N) $N -is [System.Management.Automation.Language.CommandAst] }, $true))
        $Bounded = @($Calls | Where-Object { $_.GetCommandName() -eq 'Invoke-RdaBoundedCommand' -and $_.Extent.Text -match "-CommandName 'Set-AzContext'" })
        $Bounded | Should -HaveCount 1
        $Bounded[0].Extent.Text | Should -Match '-ChangesProcessContext'
        $Bounded[0].Extent.Text | Should -MatchExactly 'Subscription = \$sub\.id'
        @($Calls | Where-Object { $_.GetCommandName() -eq 'Set-AzContext' -and $_.Extent.Text -cmatch '-Subscription\b' }) | Should -HaveCount 0
    }
}
