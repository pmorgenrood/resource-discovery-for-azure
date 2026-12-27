# How a start from Windows PowerShell 5.1 finds PowerShell 7
# Run with: Invoke-Pester ./Tests/FindPowerShell7.Tests.ps1 -Output Detailed
#
# WHY THIS TEST EXISTS
# --------------------
# winget installs PowerShell 7 as an MSIX package. Its pwsh.exe is a link that
# has no file version, so Get-Command gives 0.0.0.0, and Run-AllSubscriptions.ps1
# said that PowerShell 7 is not installed. It now asks such a pwsh for its version.
#
# Windows PowerShell 5.1 is not available to the test, so the test lifts the REAL
# block for it out of Run-AllSubscriptions.ps1, gives it the version 5.1, and runs
# it in a child pwsh. On Linux and macOS Get-Command gives 0.0.0.0 for every pwsh,
# as it does for the link on Windows, so a small shell script stands in for it.

BeforeAll {
    $script:Wrapper = Join-Path (Split-Path $PSScriptRoot -Parent) 'Run-AllSubscriptions.ps1'
    $Ast = [System.Management.Automation.Language.Parser]::ParseFile($script:Wrapper, [ref]$null, [ref]$null)
    $Found = @($Ast.EndBlock.Statements | Where-Object { $_ -is [System.Management.Automation.Language.IfStatementAst] -and $_.Clauses[0].Item1.Extent.Text -eq '$PSVersionTable.PSVersion.Major -lt 7' })
    if ($Found.Count -ne 1) { throw ('expected one block for Windows PowerShell 5.1, found {0}' -f $Found.Count) }
    $script:Block = $Found[0].Extent.Text
    $script:Pwsh = (Get-Process -Id $PID).Path
    $script:WorkDir = Join-Path ([System.IO.Path]::GetTempPath()) ('FindPowerShell7_' + [guid]::NewGuid().ToString('N'))
    $null = New-Item -ItemType Directory -Path $script:WorkDir

    # What the helper gives for a made-up command object.
    function Invoke-Helper
    {
        param([string]$Type = 'Application', $Version, [string]$Source)
        $Helper = $Found[0].Find({ param($N) $N -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $N.Name -eq 'Get-FoundPowerShell7' }, $true)
        $Helper | Should -Not -BeNullOrEmpty
        . ([ScriptBlock]::Create($Helper.Extent.Text))
        Get-FoundPowerShell7 ([pscustomobject]@{ CommandType = $Type; Version = $Version; Source = $Source })
    }

    # A folder with a stand-in 'pwsh': -Version runs $Answer, any other start says how it was started.
    function New-StandIn
    {
        param([string]$Answer, [string]$Name = 'pwsh')
        $Bin = Join-Path $script:WorkDir ([guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Path $Bin
        $File = Join-Path $Bin $Name
        $Text = "#!/bin/sh`ncase `"`$1`" in`n-Version) echo x >> '$Bin/asked'; $Answer ;;`n*) echo `"STARTED `$*`"; exit 7 ;;`nesac`n"
        [System.IO.File]::WriteAllText($File, $Text)
        & /bin/chmod +x $File
        return $Bin
    }

    # The block as Windows PowerShell 5.1 would run it, with only $Bin on the PATH.
    # -Install: a person at the screen says yes, and the installer puts the stand-in 'later' in place as pwsh.
    function Invoke-Start
    {
        param([string]$Bin, [switch]$Install, [string]$Block = $script:Block)
        $Text = $Block.Replace('$PSVersionTable.PSVersion', '$StandInVersion')
        $Lines = @('param([string]$TenantID, [string]$SubscriptionID, [switch]$SkipMetrics)', '$StandInVersion = [version]''5.1.19041.1''', ('$env:PATH = ''{0}''' -f $Bin))
        if ($Install)
        {
            $Asks = '[Environment]::UserInteractive -and -not [Console]::IsInputRedirected'
            $Text.Contains($Asks) | Should -BeTrue
            $Text = $Text.Replace($Asks, '$true')
            $Lines += 'function Read-Host { ''y'' }'
            $Lines += ('function Invoke-RestMethod {{ ''param([switch]$UseMSI, [switch]$Quiet) Move-Item -LiteralPath "{0}/later" -Destination "{0}/pwsh"'' }}' -f $Bin)
        }
        $File = Join-Path $Bin 'start.ps1'
        Set-Content -LiteralPath $File -Value ($Lines + $Text) -Encoding utf8
        $Console = @('' | & $script:Pwsh -NoProfile -NonInteractive -File $File -TenantID 'contoso.onmicrosoft.com' -SkipMetrics 2>&1 | ForEach-Object { [string]$_ })
        $Code = $LASTEXITCODE
        $Asked = if (Test-Path -LiteralPath (Join-Path $Bin 'asked')) { @(Get-Content -LiteralPath (Join-Path $Bin 'asked')).Count } else { 0 }
        return [pscustomobject]@{ Exit = $Code; Text = $Console -join "`n"; Asked = $Asked; File = $File }
    }
}

AfterAll {
    if ($script:WorkDir -and (Test-Path -LiteralPath $script:WorkDir)) { Remove-Item -LiteralPath $script:WorkDir -Recurse -Force -ErrorAction SilentlyContinue }
}

Describe 'Which found pwsh counts as PowerShell 7' {
    It 'takes one with no file version (<Version>) that says it is version 7' -ForEach @(@{ Version = [version]'0.0.0.0' }, @{ Version = $null }) {
        Invoke-Helper -Version $Version -Source $script:Pwsh | Should -Be $script:Pwsh
    }

    It 'takes one with file version <_> without starting it' -ForEach '7.2.0.0', '7.6.0.500', '8.0.0.0' {
        $NoFile = Join-Path $script:WorkDir 'no-such-pwsh'
        Invoke-Helper -Version ([version]$_) -Source $NoFile | Should -Be $NoFile
    }

    It 'does not take one with file version 6, and does not ask it' {
        # This pwsh would say 7 when asked.
        Invoke-Helper -Version ([version]'6.2.7.0') -Source $script:Pwsh | Should -BeNullOrEmpty
    }

    It 'does not take one with no file version that cannot be started' {
        Invoke-Helper -Version ([version]'0.0.0.0') -Source (Join-Path $script:WorkDir 'no-such-pwsh') | Should -BeNullOrEmpty
    }

    It 'does not take a function or an alias with that name' -ForEach 'Function', 'Alias' {
        Invoke-Helper -Type $_ -Version $null -Source $script:Pwsh | Should -BeNullOrEmpty
    }
}

# A shell script stands in for pwsh, which Windows cannot start.
Describe 'A start from Windows PowerShell 5.1' -Skip:$IsWindows {
    It 'starts the tool again in a found pwsh that says "<Says>"' -ForEach @(@{ Says = 'PowerShell 7.6.0' }, @{ Says = 'PowerShell 7.7.0-preview.5' }, @{ Says = 'PowerShell 10.0.1' }) {
        $Run = Invoke-Start -Bin (New-StandIn -Answer "echo '$Says'")
        $Run.Text | Should -BeLike ('*STARTED -NoLogo -NoProfile -File {0} *' -f $Run.File)
        $Run.Text | Should -BeLike '*-TenantID contoso.onmicrosoft.com*'
        $Run.Text | Should -BeLike '*-SkipMetrics*'
        $Run.Text | Should -Not -BeLike '*was not found*'
        $Run.Exit | Should -Be 7 -Because 'the exit code of the run in PowerShell 7 is passed on'
        $Run.Asked | Should -Be 1
    }

    It 'does not start a found pwsh that <Case>, and goes on' -ForEach @(
        @{ Case = 'is version 6'; Answer = "echo 'PowerShell 6.2.7'" }
        @{ Case = 'says nothing'; Answer = 'exit 0' }
        @{ Case = 'fails'; Answer = 'echo broken >&2; exit 1' }
        @{ Case = 'says something else'; Answer = "echo 'PowerShell 7 is not ready'" }
        @{ Case = 'says only a number'; Answer = "echo '7.6.0'" }
        @{ Case = 'is another program'; Answer = "echo 'Not PowerShell 7.6.0'" }
    ) {
        $Run = Invoke-Start -Bin (New-StandIn -Answer $Answer)
        $Run.Asked | Should -Be 1
        $Run.Text | Should -Not -BeLike '*STARTED*'
        $Run.Text | Should -BeLike '*PowerShell 7 (pwsh) was not found*'
        $Run.Exit | Should -Be 1
    }

    It 'says that PowerShell 7 was not found when there is no pwsh' {
        $Run = Invoke-Start -Bin (New-StandIn -Name 'other' -Answer 'exit 1')
        $Run.Text | Should -BeLike '*PowerShell 7 (pwsh) was not found*'
        $Run.Exit | Should -Be 1
    }

    It 'waits for a pwsh that gives no answer only until the time limit, and ends it' {
        $script:Block.Contains('.Wait(15000)') | Should -BeTrue
        $Bin = New-StandIn -Answer 'echo $$ > "${0%/*}/pid"; exec /bin/sleep 120'
        $Clock = [System.Diagnostics.Stopwatch]::StartNew()
        $Run = Invoke-Start -Bin $Bin -Block ($script:Block.Replace('.Wait(15000)', '.Wait(2000)'))
        $Clock.Elapsed.TotalSeconds | Should -BeLessThan 60
        $Run.Text | Should -Not -BeLike '*STARTED*'
        $Run.Text | Should -BeLike '*PowerShell 7 (pwsh) was not found*'
        $Run.Exit | Should -Be 1
        $Left = Get-Process -Id ([int](Get-Content -LiteralPath (Join-Path $Bin 'pid'))) -ErrorAction SilentlyContinue
        @($Left | Where-Object { $_.ProcessName -like '*sleep*' }).Count | Should -Be 0
    }

    It 'finds the pwsh that the offered install brought, which has no file version' {
        $Run = Invoke-Start -Install -Bin (New-StandIn -Name 'later' -Answer "echo 'PowerShell 7.6.0'")
        $Run.Text | Should -BeLike '*Installing PowerShell 7*'
        $Run.Text | Should -BeLike '*STARTED -NoLogo -NoProfile -File *'
        $Run.Exit | Should -Be 7
        $Run.Asked | Should -Be 1
    }

    It 'says to open a new window when the pwsh after the install is not version 7' {
        $Run = Invoke-Start -Install -Bin (New-StandIn -Name 'later' -Answer "echo 'PowerShell 6.2.7'")
        $Run.Text | Should -Not -BeLike '*STARTED*'
        $Run.Text | Should -BeLike '*installed but is not visible in this session yet*'
        $Run.Exit | Should -Be 1
    }
}

Describe 'The block for Windows PowerShell 5.1' {
    It 'uses no syntax that Windows PowerShell 5.1 cannot read' {
        $New = @('QuestionQuestion', 'QuestionQuestionEquals', 'QuestionDot', 'QuestionLBracket', 'QuestionMark', 'AndAnd', 'OrOr')
        $Tokens = $null
        $null = [System.Management.Automation.Language.Parser]::ParseInput($script:Block, [ref]$Tokens, [ref]$null)
        @($Tokens | Where-Object { $New -contains [string]$_.Kind } | ForEach-Object { $_.Extent.Text }) | Should -BeNullOrEmpty
    }
}
