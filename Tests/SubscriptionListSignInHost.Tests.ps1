# The subscription list of a run of all subscriptions while the sign-in address
# does not answer and Azure Resource Manager does.
#
# Get-AzSubscription can need a new token, so its call can fail at the sign-in
# address. The network wait then has to ask that address too (-HostUri): one
# that asks Azure Resource Manager alone says at once that Azure is back, and
# the call uses up its tries while the sign-in address is still away. The list
# is read at two places of Run-AllSubscriptions.ps1: the run, and -PreflightOnly.
#
# Each of the two statements is taken from the script and run here, with a wait
# that brings the sign-in address back only when it is asked for.
#
# Run with: Invoke-Pester ./Tests/SubscriptionListSignInHost.Tests.ps1 -Output Detailed

Describe 'The subscription list waits for the sign-in address: <Place>' -ForEach @(
    @{ Place = 'the run'; Variable = 'AllSubscriptions' }
    @{ Place = '-PreflightOnly'; Variable = 'PfAll' }
) {
    BeforeAll {
        $RepoRoot = Split-Path $PSScriptRoot -Parent
        . (Join-Path $RepoRoot 'Functions/Common.Functions.ps1')
        $Ast = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $RepoRoot 'Run-AllSubscriptions.ps1'), [ref]$null, [ref]$null)
        $script:Wanted = $Variable
        $Found = @($Ast.FindAll({ param($Node) $Node -is [System.Management.Automation.Language.AssignmentStatementAst] -and $Node.Left.Extent.Text -eq ('$' + $script:Wanted) -and $Node.Right.Extent.Text.Contains("-CommandName 'Get-AzSubscription'") }, $true))
        if ($Found.Count -ne 1) { throw ('The list in ${0} was found {1} times in Run-AllSubscriptions.ps1. Has it been changed?' -f $Variable, $Found.Count) }
        # Mock needs the command to be there, and the Az modules may not be installed.
        function Get-AzContext { param() }
        # The call itself, without the catch around it.
        $Call = @($Found[0].FindAll({ param($Node) $Node -is [System.Management.Automation.Language.CommandAst] -and $Node.GetCommandName() -eq 'Invoke-RdaBoundedAzCall' }, $true))
        $script:Call = [scriptblock]::Create($Call[0].Extent.Text)
    }

    BeforeEach {
        Reset-RdaNetworkState
        $script:SignInBack = $false
        Mock Get-AzContext { [pscustomobject]@{ Account = [pscustomobject]@{ Id = 'account-of-the-test'; Type = 'User' }; Environment = [pscustomobject]@{ ActiveDirectoryAuthority = 'https://login.microsoftonline.us/' } } }
        Mock Invoke-RdaBoundedCommand {
            if ($script:SignInBack) { return [pscustomobject]@{ Id = 'subscription-of-the-test' } }
            throw [System.Net.Http.HttpRequestException]::new('stand-in', [System.Net.Sockets.SocketException]::new([int][System.Net.Sockets.SocketError]::HostNotFound))
        }
        Mock Wait-RdaNetworkRecovery {
            if ($HostUri -ceq 'https://login.microsoftonline.us/') { $script:SignInBack = $true }
            return $true
        }
    }

    AfterEach { Reset-RdaNetworkState }

    It 'reads the list once that address answers again' {
        # What the statement reads from the script around it.
        $TenantID = 'tenant-of-the-test'
        $PfWarnings = $PfErrors = $SubWarnings = $SubErrors = [System.Collections.Generic.List[object]]::new()
        $null = $TenantID, $PfWarnings, $PfErrors, $SubWarnings, $SubErrors
        @(& $script:Call | ForEach-Object { $_.Id }) | Should -Be @('subscription-of-the-test')
        Should -Invoke Wait-RdaNetworkRecovery -Times 1 -Exactly
    }
}
