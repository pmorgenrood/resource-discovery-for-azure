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

    # A stand-in 'winget' in $Bin. It keeps its arguments, does what $Does says and ends with $Code.
    function Add-Winget
    {
        param([string]$Bin, [string]$Does = ':', [int]$Code)
        $File = Join-Path $Bin 'winget'
        [System.IO.File]::WriteAllText($File, "#!/bin/sh`necho `"`$*`" >> '$Bin/winget-ran'; echo 'winget speaks'; cd '$Bin'; $Does; exit $Code`n")
        & /bin/chmod +x $File
    }

    # The block as Windows PowerShell 5.1 would run it, with only $Bin on the PATH.
    # -Install: a person at the screen gives $Answer. Microsoft's script is a stand-in that
    # keeps how it was started and puts 'later', when it is there, in place as pwsh. As the
    # real one does, it fails when it is quiet in a window without administrator rights.
    # -WingetCode: the code winget ended with. A program on Linux cannot end with such a number.
    function Invoke-Start
    {
        param([string]$Bin, [switch]$Install, [string]$Answer = 'y', [switch]$Elevated, [int]$WingetCode, [string]$Block = $script:Block)
        $Text = $Block.Replace('$PSVersionTable.PSVersion', '$StandInVersion')
        $Lines = @('param([string]$TenantID, [string]$SubscriptionID, [switch]$SkipMetrics)', '$StandInVersion = [version]''5.1.19041.1''', ('$env:PATH = ''{0}''' -f $Bin))
        if ($Install)
        {
            $Asks = '[Environment]::UserInteractive -and -not [Console]::IsInputRedirected'
            $Text.Contains($Asks) | Should -BeTrue
            $Text = $Text.Replace($Asks, '$true')
            $Lines += ('function Read-Host {{ ''{0}'' }}' -f $Answer)
            $Lines += ('function Invoke-RestMethod {{ ''param([switch]$UseMSI, [switch]$Quiet) "MSI RUNS"; Add-Content -LiteralPath "{0}/msi-ran" -Value "UseMSI=$UseMSI Quiet=$Quiet"; if ($Quiet -and -not ${1}) {{ throw "Quiet install failed" }}; if (Test-Path -LiteralPath "{0}/later") {{ Move-Item -LiteralPath "{0}/later" -Destination "{0}/pwsh" }}'' }}' -f $Bin, [bool]$Elevated)
            # Linux has no administrator rights to ask for.
            $AsksRights = [System.Management.Automation.Language.Parser]::ParseInput($Text, [ref]$null, [ref]$null).Find({ param($N) $N -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $N.Name -eq 'Test-ElevatedWindow' }, $true)
            if ($AsksRights) { $Text = $Text.Replace($AsksRights.Extent.Text, ('function Test-ElevatedWindow {{ ${0} }}' -f [bool]$Elevated)) }
        }
        if ($PSBoundParameters.ContainsKey('WingetCode'))
        {
            $Text.Contains('$WingetCode = $LASTEXITCODE') | Should -BeTrue
            $Text = $Text.Replace('$WingetCode = $LASTEXITCODE', ('$WingetCode = {0}' -f $WingetCode))
        }
        $File = Join-Path $Bin 'start.ps1'
        Set-Content -LiteralPath $File -Value ($Lines + $Text) -Encoding utf8
        $Console = @('' | & $script:Pwsh -NoProfile -NonInteractive -File $File -TenantID 'contoso.onmicrosoft.com' -SkipMetrics 2>&1 | ForEach-Object { [string]$_ })
        $Code = $LASTEXITCODE
        $Asked = if (Test-Path -LiteralPath (Join-Path $Bin 'asked')) { @(Get-Content -LiteralPath (Join-Path $Bin 'asked')).Count } else { 0 }
        $Ran = foreach ($Name in 'winget-ran', 'msi-ran') { if (Test-Path -LiteralPath (Join-Path $Bin $Name)) { @(Get-Content -LiteralPath (Join-Path $Bin $Name)) -join '; ' } else { '' } }
        return [pscustomobject]@{ Exit = $Code; Text = $Console -join "`n"; Asked = $Asked; File = $File; Winget = $Ran[0]; Msi = $Ran[1] }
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
        $Run.Text | Should -BeLike '*PowerShell 7 is still not found.*close this window, open PowerShell 7 (pwsh)*'
        $Run.Exit | Should -Be 1
    }
}

Describe 'The offer to install PowerShell 7' -Skip:$IsWindows {
    BeforeAll {
        $script:WingetArguments = 'install --id Microsoft.PowerShell --source winget'
        # 'later' is the PowerShell 7 that an installer brings.
        function New-Computer { New-StandIn -Name 'later' -Answer "echo 'PowerShell 7.7.1'" }

        function Assert-StillNotFound
        {
            param($Run)
            $Run.Exit | Should -Be 1
            $Run.Text | Should -Not -BeLike '*STARTED*'
            $Run.Text | Should -Not -BeLike '*was installed*'
            $Said = @($Run.Text -split "`n" | Select-Object -Last 4)
            $Said[0] | Should -BeExactly 'PowerShell 7 is still not found.'
            $Said[1] | Should -BeExactly 'If the installer finished: close this window, open PowerShell 7 (pwsh) and run the same command again.'
            $Said[2] | Should -BeExactly 'If it was refused or failed: install PowerShell 7 by hand, then run the same command again:'
            $Said[3] | Should -BeLike '*https://aka.ms/install-powershell.ps1*-UseMSI*'
        }
    }

    It 'uses winget when it is there, and goes on in the PowerShell 7 it brings' {
        $Bin = New-Computer
        Add-Winget -Bin $Bin -Does '/bin/mv later pwsh'
        $Run = Invoke-Start -Install -Bin $Bin
        $Run.Winget | Should -BeExactly $script:WingetArguments -Because 'it is started once, and no switch says yes for the person'
        $Run.Msi | Should -BeExactly ''
        $Run.Text | Should -BeLike '*Installing PowerShell 7 with winget.*winget speaks*STARTED -NoLogo -NoProfile -File *'
        $Run.Text | Should -Not -BeLike '*ended with code*'
        $Run.Exit | Should -Be 7
    }

    It 'opens the setup window when winget <Case>' -ForEach @(
        @{ Case = 'fails'; Code = 1; Says = 'winget ended with code 0x00000001.' }
        @{ Case = 'has no network'; Code = 0x8A150107; Says = 'winget ended with code 0x8A150107.' }
        @{ Case = 'does not start'; Code = $null; Says = 'winget did not start: ' }
    ) {
        $Bin = New-Computer
        Add-Winget -Bin $Bin -Code 1
        $Set = @{}
        if ($null -eq $Code) { [System.IO.File]::WriteAllText((Join-Path $Bin 'winget'), "#!/no/such/program`n") }
        elseif ($Code -ne 1) { $Set.WingetCode = $Code }
        $Run = Invoke-Start -Install -Bin $Bin @Set
        $Run.Msi | Should -BeExactly 'UseMSI=True Quiet=False'
        $Run.Text | Should -BeLike "*$Says*Its setup window opens*MSI RUNS*STARTED *"
        $Run.Exit | Should -Be 7
    }

    It 'opens the setup window without winget, and says so first' {
        $Run = Invoke-Start -Install -Bin (New-Computer)
        $Run.Msi | Should -BeExactly 'UseMSI=True Quiet=False'
        $Run.Text | Should -BeLike '*Its setup window opens*answer Yes*MSI RUNS*STARTED *'
        $Run.Text | Should -Not -BeLike '*winget*'
        $Run.Exit | Should -Be 7
    }

    It 'installs quietly without winget in a window with administrator rights' {
        $Run = Invoke-Start -Install -Elevated -Bin (New-Computer)
        $Run.Msi | Should -BeExactly 'UseMSI=True Quiet=True'
        $Run.Text | Should -BeLike '*No setup window opens*MSI RUNS*STARTED *'
        $Run.Exit | Should -Be 7
    }

    It 'takes code <Hex> of winget as installed already' -ForEach @('0x8A15002B', '0x8A15004F', '0x8A150050', '0x8A150061', '0x8A150068', '0x8A15008E', '0x8A15010D', '0x8A15010E', '0x8A150114' | ForEach-Object { @{ Hex = $_ } }) {
        $Bin = New-Computer
        Add-Winget -Bin $Bin
        $Run = Invoke-Start -Install -Bin $Bin -WingetCode ([Convert]::ToInt32($Hex, 16))
        $Run.Msi | Should -BeExactly '' -Because 'there is nothing to install'
        $Run.Text | Should -Not -BeLike '*ended with code*'
        Assert-StillNotFound $Run
    }

    # The last three are not on Microsoft's page: cancelled inside winget, a no to Windows'
    # question for rights, and Ctrl+C.
    It 'takes code <Hex> of winget as a no: nothing more is installed, with or without administrator rights' -ForEach @(
        '0x8A150005', '0x8A15003A', '0x8A150041', '0x8A150042', '0x8A150046', '0x8A15006A', '0x8A150077', '0x8A15010C', '0x8A15010F', '0x8A15C00B', '0x80004004', '0x800704C7', '0xC000013A' | ForEach-Object { @{ Hex = $_ } }
    ) {
        foreach ($Rights in $false, $true)
        {
            $Bin = New-Computer
            Add-Winget -Bin $Bin
            $Run = Invoke-Start -Install -Elevated:$Rights -Bin $Bin -WingetCode ([Convert]::ToInt32($Hex, 16))
            $Run.Msi | Should -BeExactly '' -Because 'the person or a policy said no'
            $Run.Text | Should -Not -BeLike '*STARTED*'
            $Said = @($Run.Text -split "`n" | Select-Object -Last 4)
            $Said[0] | Should -BeExactly 'winget speaks'
            $Said[1] | Should -BeExactly 'winget was cancelled, blocked by a policy or not given a yes, so nothing was installed.'
            $Said[2] | Should -BeExactly 'Install PowerShell 7 by hand, then run the same command again:'
            $Said[3] | Should -BeLike '*https://aka.ms/install-powershell.ps1*-UseMSI*'
            $Run.Exit | Should -Be 1
        }
    }

    It 'says to restart Windows after code <Hex> of winget, and installs nothing more, with or without administrator rights' -ForEach @('0x8A150109', '0x8A15010A', '0x8A15010B' | ForEach-Object { @{ Hex = $_ } }) {
        foreach ($Rights in $false, $true)
        {
            $Bin = New-Computer
            Add-Winget -Bin $Bin
            $Run = Invoke-Start -Install -Elevated:$Rights -Bin $Bin -WingetCode ([Convert]::ToInt32($Hex, 16))
            $Run.Msi | Should -BeExactly ''
            $Run.Text | Should -Not -BeLike '*STARTED*'
            $Said = @($Run.Text -split "`n" | Select-Object -Last 2)
            $Said[0] | Should -BeExactly 'winget speaks'
            $Said[1] | Should -BeExactly 'winget says that Windows must restart. Restart Windows, then run the same command again.'
            $Run.Exit | Should -Be 1
        }
    }

    It 'goes on in the PowerShell 7 that is found after winget ended with code <Hex>' -ForEach @('0x00000001', '0x8A15010C', '0x8A150109' | ForEach-Object { @{ Hex = $_ } }) {
        $Bin = New-Computer
        Add-Winget -Bin $Bin -Does '/bin/mv later pwsh'
        $Run = Invoke-Start -Install -Bin $Bin -WingetCode ([Convert]::ToInt32($Hex, 16))
        $Run.Msi | Should -BeExactly ''
        $Run.Text | Should -BeLike '*STARTED *'
        $Run.Exit | Should -Be 7
    }

    It 'says what to do when winget is done and PowerShell 7 is not found' {
        $Bin = New-Computer
        Add-Winget -Bin $Bin
        $Run = Invoke-Start -Install -Bin $Bin
        $Run.Msi | Should -BeExactly ''
        Assert-StillNotFound $Run
    }

    It 'says what to do when the setup window was closed or refused' {
        $Run = Invoke-Start -Install -Bin (New-StandIn -Name 'other' -Answer 'exit 1')
        $Run.Msi | Should -BeExactly 'UseMSI=True Quiet=False'
        Assert-StillNotFound $Run
    }

    It 'installs nothing after the answer "<_>"' -ForEach 'n', '', 'later' {
        $Bin = New-Computer
        Add-Winget -Bin $Bin
        $Run = Invoke-Start -Install -Answer $_ -Bin $Bin
        $Run.Winget + $Run.Msi | Should -BeExactly ''
        $Run.Text | Should -BeLike '*Not installing. Install PowerShell 7 manually and re-run:*'
        $Run.Exit | Should -Be 1
    }

    It 'installs nothing when no person is there' {
        $Bin = New-Computer
        Add-Winget -Bin $Bin
        $Run = Invoke-Start -Bin $Bin
        $Run.Winget + $Run.Msi | Should -BeExactly ''
        $Run.Text | Should -BeLike '*PowerShell 7 (pwsh) was not found, and this is a non-interactive session*'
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
