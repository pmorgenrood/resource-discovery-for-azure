# Requires -Modules Pester
# =============================================================================
# CommonFunctionsLoad.Tests.ps1
#
# Functions/Common.Functions.ps1 is dot-sourced at the top of every entry-point
# script, so loading it must only define functions.
#
# WHY THIS TEST EXISTS
# --------------------
# The network helpers in that file keep a pool of runspaces, a list of calls
# that were given up and a marker for a lost network. The failure shape: one of
# them made, started or set at load time, so that every script that loads the
# file opens a pool, waits, prints a line or ends the process before it has
# done anything. These tests prove that the file holds only function
# definitions, and that loading it in a fresh runspace prints nothing, sets no
# global variable, stores nothing in the AppDomain, opens no runspace and ends
# quickly. And, by a parse of the network helpers named in BeforeAll (the
# functions every bounded call and network wait runs), that every throw that
# leaves its function is made
# under the preference Stop (one that its own function's catch takes may be
# plain), and that no throw, no call of a function of the file that can throw
# (one that holds a throw statement, or calls a function of the file that can
# throw) and no call by a name held in a variable stands in a try that has a
# finally and no catch, where the preference SilentlyContinue would take the
# error inside the helper. One throw stands in such a try: its function sets
# its own preference to Stop first. Not held by the parse: an error that is no
# throw statement in such a try (a call whose parameters do not bind, a method
# that throws), a script block written outside the try and run in it by a
# method or by a cmdlet such as Invoke-Command, text that is run
# (Invoke-Expression), a call through an alias of a function, and a try whose
# only catches are typed for another type. One parse more:
# Invoke-RdaBoundedCommand keeps what a try statement hands back in a variable
# only where it reads the Azure context, so that a failure of its set-up is
# thrown from the catch that took it and is not held in a variable first.
#
# The last tests hold what Extension/Metrics.ps1 needs: it copies
# Get-RdaExceptionChain and Test-RdaNetworkFailure by their text into its
# ForEach-Object -Parallel runspaces. The failure shape: a call of another
# function of the file in either one, which the copy does not find, so a
# metric request that failed for a lost network is read as an ordinary error.
# By a parse: neither calls a function of the file but Get-RdaExceptionChain.
# By a call: copied by their text alone into a runspace of their own, they
# answer there, and write no error.
#
# The seam: the file is parsed, and loaded by a PowerShell instance of its own.
# No Azure, no network.
#
# Run with:
#   Invoke-Pester ./Tests/CommonFunctionsLoad.Tests.ps1 -Output Detailed
# =============================================================================

BeforeAll {
    $script:CommonFile = Join-Path (Split-Path $PSScriptRoot -Parent) 'Functions/Common.Functions.ps1'
    # The helpers the parse below holds.
    $script:NetworkFunctions = @(
        'Get-RdaCallTimeoutSeconds', 'Get-RdaBoundedCallPool', 'Get-RdaBoundedCallState', 'Invoke-RdaBoundedCommand',
        'Invoke-RdaBoundedAzCall', 'Switch-RdaProcessTenant', 'Get-RdaAbandonedCallQueue', 'Reset-RdaNetworkState',
        'Test-RdaNetworkDown', 'Get-RdaExceptionChain', 'Test-RdaBoundedTimeout', 'Test-RdaNetworkFailure',
        'Test-RdaAzureEndpoint', 'Get-RdaElapsedSeconds', 'Wait-RdaNetworkRecovery'
    )
}

Describe 'Loading Functions/Common.Functions.ps1' {

    It 'finds only function definitions in the file, and no code outside them' {
        $Errors = $null
        $Ast = [System.Management.Automation.Language.Parser]::ParseFile($script:CommonFile, [ref]$null, [ref]$Errors)
        @($Errors) | Should -HaveCount 0
        $Ast.ParamBlock | Should -BeNullOrEmpty
        $Ast.BeginBlock | Should -BeNullOrEmpty
        $Ast.ProcessBlock | Should -BeNullOrEmpty
        $Outside = @($Ast.EndBlock.Statements | Where-Object { $_ -isnot [System.Management.Automation.Language.FunctionDefinitionAst] })
        @($Outside | ForEach-Object { $_.Extent.Text.Split("`n")[0] }) | Should -HaveCount 0
    }

    It 'makes each throw of the network helpers that leaves its function under the preference Stop, and puts no throw, no call of a function that can throw and no call by a name held in a variable in the body of a try that has a finally and no catch, but the one throw made after its function sets its own preference to Stop' {
        $Ast = [System.Management.Automation.Language.Parser]::ParseFile($script:CommonFile, [ref]$null, [ref]$null)
        $Net = @($Ast.FindAll({ param($N) $N -is [System.Management.Automation.Language.FunctionDefinitionAst] -and ($N.Name -replace '^Global:', '') -in $script:NetworkFunctions }, $true))
        @($Net | ForEach-Object { $_.Name -replace '^Global:', '' }) | Should -Be $script:NetworkFunctions
        $IsStop = { param($S) $S -is [System.Management.Automation.Language.AssignmentStatementAst] -and $S.Left.Extent.Text -eq '$ErrorActionPreference' -and $S.Right.Extent.Text -eq "'Stop'" }
        # What stands between a node and its function: 'catchall' when a try body with a catch of every error holds it,
        # 'finally' for each try body with a finally and no catch.
        $Between = {
            param($Node)
            $Kinds = [System.Collections.Generic.List[string]]::new(); $Child = $Node; $P = $Node.Parent
            while ($null -ne $P -and $P -isnot [System.Management.Automation.Language.FunctionDefinitionAst])
            {
                if ($P -is [System.Management.Automation.Language.TryStatementAst] -and [object]::ReferenceEquals($P.Body, $Child))
                {
                    if (@($P.CatchClauses | Where-Object { $_.IsCatchAll }).Count -gt 0) { $Kinds.Add('catchall') }
                    elseif ($P.CatchClauses.Count -eq 0 -and $null -ne $P.Finally) { $Kinds.Add('finally') }
                }
                $Child = $P; $P = $P.Parent
            }
            , $Kinds
        }
        $Throws = @($Net | ForEach-Object { $_.Body.FindAll({ param($N) $N -is [System.Management.Automation.Language.ThrowStatementAst] }, $true) })
        $Throws.Count | Should -BeGreaterThan 0
        $Plain = @(); $InFinally = @()
        foreach ($T in $Throws)
        {
            $Block = $T.Parent
            while ($null -ne $Block -and $Block -isnot [System.Management.Automation.Language.ScriptBlockExpressionAst] -and $Block -isnot [System.Management.Automation.Language.FunctionDefinitionAst]) { $Block = $Block.Parent }
            $Child = $Block -is [System.Management.Automation.Language.ScriptBlockExpressionAst] -and (& $IsStop $Block.ScriptBlock.EndBlock.Statements[0])
            $Index = [array]::IndexOf(@($T.Parent.Statements), $T)
            $Own = $Index -ge 1 -and (& $IsStop $T.Parent.Statements[$Index - 1])
            $Kinds = & $Between $T
            # A throw that its own function's catch takes does not leave the function by itself.
            if (-not $Child -and -not $Own -and $Kinds -notcontains 'catchall') { $Plain += $T.Extent.StartLineNumber }
            if ($Kinds -contains 'finally' -and -not $Own) { $InFinally += $T.Extent.StartLineNumber }
        }
        $Plain | Should -HaveCount 0
        $InFinally | Should -HaveCount 0
        @($Throws | Where-Object { (& $Between $_) -contains 'finally' }) | Should -HaveCount 1
        # A call of a function of the file that can throw, in such a try body, would be taken there too. A function can
        # throw when it holds a throw, or calls a function of the file that can.
        $Functions = $Net
        $Throwing = @($Functions | Where-Object { $_.Body.Find({ param($X) $X -is [System.Management.Automation.Language.ThrowStatementAst] }, $true) } | ForEach-Object { $_.Name -replace '^Global:', '' })
        do
        {
            $Known = $Throwing.Count
            $Throwing += @($Functions | Where-Object { ($_.Name -replace '^Global:', '') -notin $Throwing -and $_.Body.Find({ param($X) $X -is [System.Management.Automation.Language.CommandAst] -and ($X.GetCommandName() -replace '^Global:', '') -in $Throwing }, $true) } | ForEach-Object { $_.Name -replace '^Global:', '' })
        } while ($Throwing.Count -gt $Known)
        $Calls = @($Net | ForEach-Object { $_.Body.FindAll({ param($N) $N -is [System.Management.Automation.Language.CommandAst] -and ($N.GetCommandName() -replace '^Global:', '') -in $Throwing }, $true) })
        $Calls.Count | Should -BeGreaterThan 0
        @($Calls | Where-Object { (& $Between $_) -contains 'finally' } | ForEach-Object { $_.Extent.StartLineNumber }) | Should -HaveCount 0
        # A call by a name held in a variable (& $Name) cannot be read by a parse: none stands in such a try.
        $ByVariable = @($Net | ForEach-Object { $_.Body.FindAll({ param($N) $N -is [System.Management.Automation.Language.CommandAst] -and $null -eq $N.GetCommandName() -and $N.CommandElements[0] -isnot [System.Management.Automation.Language.ScriptBlockExpressionAst] }, $true) })
        @($ByVariable | Where-Object { (& $Between $_) -contains 'finally' } | ForEach-Object { $_.Extent.StartLineNumber }) | Should -HaveCount 0
        @($Net | ForEach-Object { $_.Body.FindAll({ param($N) $N -is [System.Management.Automation.Language.TrapStatementAst] }, $true) }) | Should -HaveCount 0
    }

    It 'keeps what a try statement hands back in a variable only where Invoke-RdaBoundedCommand reads the Azure context: a failure is thrown from its catch' {
        $Ast = [System.Management.Automation.Language.Parser]::ParseFile($script:CommonFile, [ref]$null, [ref]$null)
        $Function = $Ast.Find({ param($N) $N -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $N.Name -eq 'Global:Invoke-RdaBoundedCommand' }, $true)
        $Function | Should -Not -BeNullOrEmpty
        $Kept = @($Function.Body.FindAll({ param($N) $N -is [System.Management.Automation.Language.AssignmentStatementAst] -and $N.Right -is [System.Management.Automation.Language.TryStatementAst] }, $true) | ForEach-Object { $_.Left.Extent.Text })
        $Kept | Should -Be @('$Context')
    }

    It 'prints nothing, sets no global, stores nothing, opens no runspace and ends quickly when loaded' {
        # The three steps run one after the other in one fresh runspace, so the
        # variables of the steps themselves are not counted as the file's.
        $Snapshot = {
            [pscustomobject]@{
                Globals   = @(Get-Variable -Scope Global | ForEach-Object { $_.Name })
                Pool      = [AppDomain]::CurrentDomain.GetData('Rda.BoundedCallPools')
                Abandoned = [AppDomain]::CurrentDomain.GetData('Rda.Abandoned.Runspace')
                Runspaces = @(Get-Runspace).Count
            }
        }
        $Shell = [powershell]::Create()
        try
        {
            $Before = @($Shell.AddScript($Snapshot).Invoke())[0]
            $Shell.Commands.Clear()
            $Clock = [System.Diagnostics.Stopwatch]::StartNew()
            $Printed = @($Shell.AddScript('. $args[0]').AddArgument($script:CommonFile).Invoke())
            $Seconds = $Clock.Elapsed.TotalSeconds
            $HadErrors = $Shell.HadErrors
            $Streams = @($Shell.Streams.Error) + @($Shell.Streams.Warning) + @($Shell.Streams.Information) + @($Shell.Streams.Verbose)
            $Shell.Commands.Clear()
            $After = @($Shell.AddScript($Snapshot).Invoke())[0]
            $HadErrors | Should -BeFalse
            $Streams | Should -HaveCount 0
            $Printed | Should -HaveCount 0
            @($After.Globals | Where-Object { $Before.Globals -notcontains $_ }) | Should -HaveCount 0
            [object]::ReferenceEquals($After.Pool, $Before.Pool) | Should -BeTrue
            [object]::ReferenceEquals($After.Abandoned, $Before.Abandoned) | Should -BeTrue
            $After.Runspaces | Should -Be $Before.Runspaces
            $Seconds | Should -BeLessThan 5
        }
        finally
        {
            $Shell.Dispose()
        }
    }
}

Describe 'The functions that Extension/Metrics.ps1 copies by their text' {

    BeforeAll {
        . $script:CommonFile
    }

    It 'calls no function of the file in Get-RdaExceptionChain and Test-RdaNetworkFailure but Get-RdaExceptionChain' {
        $Ast = [System.Management.Automation.Language.Parser]::ParseFile($script:CommonFile, [ref]$null, [ref]$null)
        $Defined = @($Ast.FindAll({ param($N) $N -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true) | ForEach-Object { $_.Name -replace '^Global:', '' })
        foreach ($Name in 'Get-RdaExceptionChain', 'Test-RdaNetworkFailure')
        {
            $Function = $Ast.Find({ param($N) $N -is [System.Management.Automation.Language.FunctionDefinitionAst] -and ($N.Name -replace '^Global:', '') -eq $Name }, $true)
            $Function | Should -Not -BeNullOrEmpty
            $Called = @($Function.Body.FindAll({ param($N) $N -is [System.Management.Automation.Language.CommandAst] }, $true) | ForEach-Object { $_.GetCommandName() } | Where-Object { $_ -and $Defined -contains $_ -and $_ -ne 'Get-RdaExceptionChain' })
            $Called | Should -HaveCount 0 -Because ('{0} is copied by its text' -f $Name)
        }
    }

    It 'answers in another runspace when the two are copied there by their text alone (preference <Preference>)' -ForEach @(@{ Preference = 'Continue' }, @{ Preference = 'Stop' }) {
        $Texts = @{ Chain = ${function:Get-RdaExceptionChain}.ToString(); Test = ${function:Test-RdaNetworkFailure}.ToString() }
        $Copy = @'
param($Texts, $Preference)
$ErrorActionPreference = $Preference
Set-Item -Path function:Get-RdaExceptionChain -Value ([scriptblock]::Create($Texts.Chain))
Set-Item -Path function:Test-RdaNetworkFailure -Value ([scriptblock]::Create($Texts.Test))
(Get-RdaExceptionChain -Exception ([System.InvalidOperationException]::new('outer', [System.IO.IOException]::new('inner')))).Count
Test-RdaNetworkFailure -Exception ([System.Net.Http.HttpRequestException]::new('lost', [System.Net.Sockets.SocketException]::new([int][System.Net.Sockets.SocketError]::ConnectionReset)))
Test-RdaNetworkFailure -Exception ([System.InvalidOperationException]::new('an ordinary error'))
'@
        $Shell = [powershell]::Create()
        try
        {
            $Out = @($Shell.AddScript($Copy).AddArgument($Texts).AddArgument($Preference).Invoke())
            @($Shell.Streams.Error) | Should -HaveCount 0
            $Out | Should -Be @(2, $true, $false)
        }
        finally { $Shell.Dispose() }
    }
}
