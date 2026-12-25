# Requires -Modules Pester
# =============================================================================
# BoundedCallMemory.Tests.ps1
#
# What a time-limited call that was given up leaves in memory
# (Clear-RdaEndedCall in Functions/Common.Functions.ps1).
#
# WHY THIS TEST EXISTS
# --------------------
# A call that ran out of its time limit is told to stop and left behind, since
# waiting for it could hang the run. The failure shape: it also keeps its output
# and its parameters after it has ended, and each set of replaced runspaces stays
# open with the Az modules it loaded, until the process ends. A long run through
# a bad network then grows with every call it gives up. The opposite shape: the
# clean-up closes a runspace pool while a call still runs in it, which waits for
# that call, or breaks a call of another runspace that was handed the pool. These
# tests prove that an ended call is freed at the next call, that a replaced pool is
# closed once its last call has ended and not before, that a pool whose opening
# was given up is closed once that opening has ended, that a call in another
# runspace keeps its pool, and that a running call holds nobody up.
#
# No Azure, no network. The slow calls are ForEach-Object with a script that
# waits for an event of the test.
#
# Run with:
#   Invoke-Pester ./Tests/BoundedCallMemory.Tests.ps1 -Output Detailed
# =============================================================================

BeforeAll {
    $script:Common = Join-Path (Split-Path $PSScriptRoot -Parent) 'Functions/Common.Functions.ps1'
    . $script:Common
    $script:Done = @('Completed', 'Failed', 'Stopped')
    # Ends when $InputObject.Gate is set, whatever asks it to stop.
    $script:Block = [scriptblock]::Create('$_.Gate.Wait(20000)')

    function Wait-Until([scriptblock]$Test, [int]$Seconds = 20)
    {
        $Clock = [System.Diagnostics.Stopwatch]::StartNew()
        while (-not (& $Test) -and $Clock.Elapsed.TotalSeconds -lt $Seconds) { [System.Threading.Thread]::Sleep(50) }
        return [bool](& $Test)
    }

    # Gives up one call that holds $Holder, and gives its PowerShell instance.
    function New-GivenUpCall([object]$Holder)
    {
        try { $null = Invoke-RdaBoundedCommand -CommandName 'ForEach-Object' -Parameters @{ InputObject = $Holder; Process = $script:Block } -TimeoutSeconds 0.3 }
        catch { if (-not (Test-RdaBoundedTimeout -Exception $_.Exception)) { throw } }
        return @((Get-RdaAbandonedCallQueue -Kind Runspace).ToArray())[-1]
    }

    function Invoke-FineCall { return (Invoke-RdaBoundedCommand -CommandName 'ForEach-Object' -Parameters @{ InputObject = 7; Process = [scriptblock]::Create('$_ + 1') } -TimeoutSeconds 20) }

    # The pools of the next calls are replaced, as after 8 given-up calls.
    function Set-PoolsDue
    {
        $State = Get-RdaBoundedCallState
        [System.Threading.Monitor]::Enter($State)
        try { $State.Abandoned = 8 } finally { [System.Threading.Monitor]::Exit($State) }
    }

    function Get-PoolNow { return (Get-RdaBoundedCallState).Pools['Microsoft.PowerShell.Core'] }
}

Describe 'A given-up call that has ended' {

    BeforeEach { $script:Gate = [System.Threading.ManualResetEventSlim]::new($false) }
    AfterEach { $script:Gate.Set() }

    It 'is freed at the next call: what its parameters held can be collected' {
        # In a function of its own, so no variable of the test holds the object.
        function Get-HeldReference
        {
            $Holder = [pscustomobject]@{ Gate = $script:Gate; Payload = [byte[]]::new(1000000) }
            $null = New-GivenUpCall -Holder $Holder
            return [System.WeakReference]::new($Holder.Payload)
        }
        $Held = Get-HeldReference
        $Shell = @((Get-RdaAbandonedCallQueue -Kind Runspace).ToArray())[-1]
        $script:Gate.Set()
        Wait-Until { $script:Done -contains [string]$Shell.InvocationStateInfo.State } | Should -BeTrue
        Invoke-FineCall | Should -Be 8
        $Shell.Commands.Commands.Count | Should -Be 0
        Wait-Until { [GC]::Collect(); [GC]::WaitForPendingFinalizers(); -not $Held.IsAlive } -Seconds 10 | Should -BeTrue
    }

    It 'stays in the list with its state, and counts as not stuck' {
        $Queue = Get-RdaAbandonedCallQueue -Kind Runspace
        $Before = $Queue.Count
        $StuckBefore = Get-RdaStuckCallCount -Kind Runspace
        $Shell = New-GivenUpCall -Holder ([pscustomobject]@{ Gate = $script:Gate })
        Get-RdaStuckCallCount -Kind Runspace | Should -Be ($StuckBefore + 1)
        $script:Gate.Set()
        Wait-Until { $script:Done -contains [string]$Shell.InvocationStateInfo.State } | Should -BeTrue
        $null = Invoke-FineCall
        $Queue.Count | Should -Be ($Before + 1)
        $script:Done | Should -Contain ([string]$Shell.InvocationStateInfo.State)
        Get-RdaStuckCallCount -Kind Runspace | Should -Be $StuckBefore
    }
}

Describe 'A pool that was replaced' {

    BeforeEach {
        $script:Gate = [System.Threading.ManualResetEventSlim]::new($false)
        $null = Invoke-FineCall
    }
    AfterEach { $script:Gate.Set() }

    It 'stays open while a given-up call runs in it, holds no other call up, and is closed once that call has ended' {
        $Old = Get-PoolNow
        $Shell = New-GivenUpCall -Holder ([pscustomobject]@{ Gate = $script:Gate })
        Set-PoolsDue
        $Clock = [System.Diagnostics.Stopwatch]::StartNew()
        Invoke-FineCall | Should -Be 8
        Invoke-FineCall | Should -Be 8
        $Clock.Elapsed.TotalSeconds | Should -BeLessThan 10 -Because 'the gate opens after 20 s by itself'
        [object]::ReferenceEquals((Get-PoolNow), $Old) | Should -BeFalse
        [string]$Old.RunspacePoolStateInfo.State | Should -Be 'Opened'
        $script:Done | Should -Not -Contain ([string]$Shell.InvocationStateInfo.State)
        $script:Gate.Set()
        Wait-Until { $script:Done -contains [string]$Shell.InvocationStateInfo.State } | Should -BeTrue
        Invoke-FineCall | Should -Be 8
        Wait-Until { [string]$Old.RunspacePoolStateInfo.State -eq 'Closed' } | Should -BeTrue
    }

    It 'is closed at the replacement when no call runs in it' {
        $Old = Get-PoolNow
        Set-PoolsDue
        Invoke-FineCall | Should -Be 8
        Wait-Until { $null = Invoke-FineCall; [string]$Old.RunspacePoolStateInfo.State -eq 'Closed' } | Should -BeTrue
    }

    It 'stays open for a call of another runspace that runs in it, and that call gets its answer' {
        $Old = Get-PoolNow
        $Other = [powershell]::Create()
        try
        {
            $null = $Other.AddScript('param($C, $H, $B) . $C; Invoke-RdaBoundedCommand -CommandName "ForEach-Object" -Parameters @{ InputObject = $H; Process = $B } -TimeoutSeconds 60').AddArgument($script:Common).AddArgument([pscustomobject]@{ Gate = $script:Gate }).AddArgument([scriptblock]::Create('$_.Gate.Wait(20000)'))
            $Handle = $Other.BeginInvoke()
            Wait-Until { $Old.GetAvailableRunspaces() -lt $Old.GetMaxRunspaces() } | Should -BeTrue
            Set-PoolsDue
            Invoke-FineCall | Should -Be 8
            Invoke-FineCall | Should -Be 8
            [string]$Old.RunspacePoolStateInfo.State | Should -Be 'Opened'
            $script:Gate.Set()
            $Handle.AsyncWaitHandle.WaitOne(20000) | Should -BeTrue
            @($Other.EndInvoke($Handle)) | Should -Be @($true)
            $Other.Streams.Error.Count | Should -Be 0
        }
        finally { $script:Gate.Set(); $Other.Dispose() }
        Invoke-FineCall | Should -Be 8
        Wait-Until { [string]$Old.RunspacePoolStateInfo.State -eq 'Closed' } | Should -BeTrue
    }

    It 'gives back every pool: no user is left once no call runs' {
        $null = Invoke-FineCall
        try { $null = Invoke-RdaBoundedCommand -CommandName 'ForEach-Object' -Parameters @{ InputObject = 1; Process = [scriptblock]::Create('throw 1') } -TimeoutSeconds 20 } catch { $null = $_ }
        try { $null = Invoke-RdaBoundedCommand -CommandName 'ForEach-Object' -Parameters @{ 7 = 'a key that is no string' } -TimeoutSeconds 20 } catch { $null = $_ }
        $null = Invoke-FineCall
        $State = Get-RdaBoundedCallState
        [int]$State.Users[(Get-PoolNow).InstanceId] | Should -Be 0
        $State.Left.Count | Should -Be 0
    }
}

Describe 'A pool whose opening was given up' {

    BeforeAll {
        # A module whose import waits for an event of the test, once one is set.
        $script:SlowModule = Join-Path $TestDrive 'RdaTestSlowImport.psm1'
        Set-Content -LiteralPath $script:SlowModule -Encoding utf8 -Value @(
            '$Gate = [AppDomain]::CurrentDomain.GetData(''RdaTestImportGate'')'
            'if ($null -ne $Gate) { $null = $Gate.Wait(20000) }'
            'function Get-RdaTestSlowImport { 1 }'
        )
        Import-Module $script:SlowModule
    }
    BeforeEach {
        $script:Gate = [System.Threading.ManualResetEventSlim]::new($false)
        [AppDomain]::CurrentDomain.SetData('RdaTestImportGate', $script:Gate)
    }
    AfterEach {
        $script:Gate.Set()
        [AppDomain]::CurrentDomain.SetData('RdaTestImportGate', $null)
    }
    AfterAll { Remove-Module -Name 'RdaTestSlowImport' -ErrorAction SilentlyContinue }

    It 'is left alone while it opens, and is closed at a later call once it has opened' {
        $State = Get-RdaBoundedCallState
        $Before = $State.Opening.Count
        $Failure = $null
        try { $null = Get-RdaBoundedCallPool -Command (Get-Command -Name 'Get-RdaTestSlowImport') -TimeoutSeconds 0.3 } catch { $Failure = $_ }
        Test-RdaBoundedTimeout -Exception $Failure | Should -BeTrue
        $State.Opening.Count | Should -Be ($Before + 1)
        $Entry = $State.Opening[$State.Opening.Count - 1]
        Invoke-FineCall | Should -Be 8
        $State.Opening.Count | Should -Be ($Before + 1)
        $script:Gate.Set()
        Wait-Until { $Entry.Handle.IsCompleted } | Should -BeTrue
        Invoke-FineCall | Should -Be 8
        $State.Opening.Count | Should -Be $Before
        Wait-Until { [string]$Entry.Pool.RunspacePoolStateInfo.State -eq 'Closed' } | Should -BeTrue
    }
}

Describe 'A given-up metric request, kept as a thread job' {

    It 'is freed when the list is asked for once it has ended, and its state can still be read' {
        $Job = Start-ThreadJob -ScriptBlock { [byte[]]::new(1000) } -StreamingHost $Host
        (Get-RdaAbandonedCallQueue -Kind ThreadJob).Enqueue($Job)
        Wait-Until { $script:Done -contains [string]$Job.State } | Should -BeTrue
        $Queue = Get-RdaAbandonedCallQueue -Kind ThreadJob
        @($Queue.ToArray())[-1] | Should -Be $Job
        [string]$Job.State | Should -Be 'Completed'
        $Inner = $Job.GetType().GetField('_ps', [System.Reflection.BindingFlags]'NonPublic, Instance')
        if ($null -ne $Inner) { { $Inner.GetValue($Job).Invoke() } | Should -Throw -ExceptionType ([System.Management.Automation.MethodInvocationException]) }
        Get-RdaStuckCallCount -Kind ThreadJob | Should -Be 0
        Remove-Job -Job $Job -Force -ErrorAction SilentlyContinue
    }

    It 'that still runs is left alone' {
        $Gate = [System.Threading.ManualResetEventSlim]::new($false)
        $Job = Start-ThreadJob -ScriptBlock { param($G) $G.Wait(20000); 'answer' } -ArgumentList $Gate -StreamingHost $Host
        try
        {
            Wait-Until { [string]$Job.State -eq 'Running' } | Should -BeTrue
            (Get-RdaAbandonedCallQueue -Kind ThreadJob).Enqueue($Job)
            $Clock = [System.Diagnostics.Stopwatch]::StartNew()
            $null = Get-RdaAbandonedCallQueue -Kind ThreadJob
            $Clock.Elapsed.TotalSeconds | Should -BeLessThan 5
            [string]$Job.State | Should -Be 'Running'
        }
        finally { $Gate.Set() }
        @(Receive-Job -Job $Job -Wait) | Should -Contain 'answer'
        Remove-Job -Job $Job -Force -ErrorAction SilentlyContinue
    }
}
