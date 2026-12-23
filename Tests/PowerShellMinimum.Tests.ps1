# The lowest PowerShell the tool runs on, stated once and checked where a run starts
# Run with: Invoke-Pester ./Tests/PowerShellMinimum.Tests.ps1 -Output Detailed
#
# WHY THIS TEST EXISTS
# --------------------
# The Az modules the tool needs do not load on PowerShell 7.0 or 7.1, so the
# two scripts that start a run (Run-AllSubscriptions.ps1 and
# ResourceInventory.ps1) stop there with their own message: the version found,
# the version needed and the command that upgrades PowerShell on that system,
# and exit 1, as their other setup stops do. Neither script has a #Requires
# line: PowerShell applies one before any line of the script runs, so that
# message would never print, and Windows PowerShell 5.1 could not re-launch
# the wrapper under PowerShell 7. Every other script and functions file states
# the same minimum in its #Requires line, as the README does, and so does each
# sentence of the README and of the two scripts that says what PowerShell the
# tool needs.
#
# $PSVersionTable cannot be replaced, so the cases lift each script's REAL
# check from its parsed source, read the version from a stand-in table in its
# place, and run it in a child pwsh.

BeforeDiscovery {
    $script:Scripts = @('Run-AllSubscriptions.ps1', 'ResourceInventory.ps1')
    $script:Cases = @(
        foreach ($Name in $script:Scripts)
        {
            # Windows PowerShell 5.1 has no Platform or OS in $PSVersionTable.
            @{ Name = $Name; Version = '5.1.19041'; Platform = ''; Os = ''; Stops = $true; Commands = @('winget install --id Microsoft.PowerShell --source winget') }
            @{ Name = $Name; Version = '7.0.13'; Platform = 'Win32NT'; Os = 'Microsoft Windows 10.0.19045'; Stops = $true; Commands = @('winget upgrade --id Microsoft.PowerShell') }
            @{ Name = $Name; Version = '7.1.7'; Platform = 'Unix'; Os = 'Darwin 23.6.0 Darwin Kernel Version 23.6.0'; Stops = $true; Commands = @('brew update && brew upgrade powershell') }
            @{ Name = $Name; Version = '7.0.13'; Platform = 'Unix'; Os = 'Linux 5.15.0-91-generic'; Stops = $true; Commands = @('sudo apt-get update && sudo apt-get install -y powershell', 'sudo dnf upgrade -y powershell') }
            @{ Name = $Name; Version = '7.2.0'; Platform = 'Unix'; Os = 'Linux 5.15.0-91-generic'; Stops = $false; Commands = @() }
            @{ Name = $Name; Version = '7.4.6'; Platform = 'Win32NT'; Os = 'Microsoft Windows 10.0.19045'; Stops = $false; Commands = @() }
        }
    )
}

BeforeAll {
    $script:Root = Split-Path $PSScriptRoot -Parent
    $script:Minimum = '7.2'

    function Get-MinimumCheck
    {
        param([string]$Name)
        $Ast = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $script:Root $Name), [ref]$null, [ref]$null)
        @($Ast.EndBlock.Statements | Where-Object { $_ -is [System.Management.Automation.Language.IfStatementAst] -and $_.Clauses[0].Item1.Extent.Text -like '*$PSVersionTable.PSVersion.Minor -lt*' })
    }

    function Invoke-MinimumCheck
    {
        param([string]$Name, [string]$Version, [string]$Platform, [string]$Os)
        $Check = @(Get-MinimumCheck -Name $Name)
        if ($Check.Count -ne 1) { throw ('expected one PowerShell minimum check in {0}, found {1}' -f $Name, $Check.Count) }
        $Text = $Check[0].Extent.Text -replace '\$PSVersionTable\b', '$StandInVersionTable'
        $File = Join-Path $TestDrive ('check_' + [guid]::NewGuid().ToString('N').Substring(0, 8) + '.ps1')
        $Lines = @(
            ('$StandInVersionTable = @{{ PSVersion = [version]''{0}''; Platform = ''{1}''; OS = ''{2}'' }}' -f $Version, $Platform, $Os),
            $Text,
            'Write-Host ''check passed''',
            'exit 0'
        )
        Set-Content -LiteralPath $File -Value $Lines -Encoding utf8
        $Console = @(& (Get-Process -Id $PID).Path -NoProfile -NonInteractive -File $File 2>&1 | ForEach-Object { [string]$_ })
        [pscustomobject]@{ Exit = $LASTEXITCODE; Console = $Console }
    }
}

Describe 'The PowerShell minimum' {
    It 'is PowerShell 7.2 or later in the README' {
        $Readme = Get-Content -LiteralPath (Join-Path $script:Root 'README.md') -Raw
        $Readme.Contains(('[PowerShell {0} or later](' -f $script:Minimum)) | Should -BeTrue -Because 'the prerequisites name the minimum'
        $Readme.Contains('[PowerShell 7 or later](') | Should -BeFalse -Because 'no line names a lower one'
    }

    It 'is the version of every #Requires line of the tool' {
        $Files = @(Get-ChildItem -LiteralPath $script:Root -Filter '*.ps1' -Recurse -File | Where-Object { $_.FullName -notlike ('*{0}Tests{0}*' -f [System.IO.Path]::DirectorySeparatorChar) })
        $Lines = @($Files | Select-String -Pattern '^#Requires\s+-Version\s+(\S+)')
        $Lines.Count | Should -BeGreaterThan 0
        $Wrong = @($Lines | Where-Object { $_.Matches[0].Groups[1].Value -ne $script:Minimum } | ForEach-Object { '{0}: {1}' -f $_.Path, $_.Line })
        $Wrong | Should -BeNullOrEmpty
    }

    It 'is the version wherever a comment of the tool, of a test or of a test helper quotes that #Requires line' {
        $Quoted = @(Get-ChildItem -LiteralPath $script:Root -Filter '*.ps1' -Recurse -File | Select-String -Pattern '\(#Requires -Version ([0-9.]+)\)')
        $Quoted.Count | Should -BeGreaterThan 0
        @($Quoted | Where-Object { $_.Matches[0].Groups[1].Value -ne $script:Minimum } | ForEach-Object { '{0}:{1}: {2}' -f $_.Filename, $_.LineNumber, $_.Line }) | Should -BeNullOrEmpty
    }

    It 'is the version wherever the README or a script that starts a run says what PowerShell the tool needs' {
        # "PowerShell 7 or later", "PowerShell 7 and the Az modules", "PowerShell
        # 7 to the Az.Accounts load" and "needs PowerShell 7" each state the
        # minimum. A script comment that runs on to the next line is read as one.
        $Pattern = '(?i)PowerShell (7(?:\.\d+)?)(?= or later| or newer| or higher| and the | to the )|(?:requires|needs|need) PowerShell (7(?:\.\d+)?)'
        $Said = @(
            foreach ($Name in 'README.md', 'Run-AllSubscriptions.ps1', 'ResourceInventory.ps1')
            {
                $Text = [System.IO.File]::ReadAllText((Join-Path $script:Root $Name))
                if ($Name -like '*.ps1') { $Text = $Text -replace '\r?\n[ \t]*#[ \t]*', ' ' }
                foreach ($Match in [regex]::Matches($Text, $Pattern))
                {
                    $Version = if ($Match.Groups[1].Success) { $Match.Groups[1].Value } else { $Match.Groups[2].Value }
                    [pscustomobject]@{ Said = ('{0}: {1}' -f $Name, $Text.Substring($Match.Index, [Math]::Min(60, $Text.Length - $Match.Index))); Version = $Version }
                }
            }
        )
        $Said.Count | Should -BeGreaterThan 0
        @($Said | Where-Object { $_.Version -ne $script:Minimum } | ForEach-Object { $_.Said }) | Should -BeNullOrEmpty
    }

    It 'is checked by <_> with no #Requires line that would stop it first' -ForEach @('Run-AllSubscriptions.ps1', 'ResourceInventory.ps1') {
        @(Select-String -LiteralPath (Join-Path $script:Root $_) -Pattern '^\s*#Requires\b').Count | Should -Be 0
        @(Get-MinimumCheck -Name $_).Count | Should -Be 1
    }

    It 'is checked word for word the same in both scripts that start a run' {
        (Get-MinimumCheck -Name 'Run-AllSubscriptions.ps1')[0].Extent.Text | Should -BeExactly (Get-MinimumCheck -Name 'ResourceInventory.ps1')[0].Extent.Text
    }

    It 'is checked first in ResourceInventory.ps1' {
        $Ast = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $script:Root 'ResourceInventory.ps1'), [ref]$null, [ref]$null)
        $Ast.EndBlock.Statements[0].Extent.Text | Should -BeExactly (Get-MinimumCheck -Name 'ResourceInventory.ps1')[0].Extent.Text
    }

    It 'is checked in the wrapper after the Windows PowerShell re-launch and before its functions load' {
        $Src = Get-Content -LiteralPath (Join-Path $script:Root 'Run-AllSubscriptions.ps1') -Raw
        $At = (Get-MinimumCheck -Name 'Run-AllSubscriptions.ps1')[0].Extent.StartOffset
        $Src.IndexOf('if ($PSVersionTable.PSVersion.Major -lt 7)') | Should -BeLessThan $At
        $Src.IndexOf('$FunctionsFile = Join-Path $PSScriptRoot') | Should -BeGreaterThan $At
    }
}

Describe '<Name> on PowerShell <Version> (<Os>)' -ForEach $script:Cases {
    BeforeAll {
        $script:Run = Invoke-MinimumCheck -Name $Name -Version $Version -Platform $Platform -Os $Os
        $script:Text = $script:Run.Console -join "`n"
    }

    It 'ends with exit 1 only when it stops' {
        $script:Run.Exit | Should -Be $(if ($Stops) { 1 } else { 0 }) -Because $script:Text
        @($script:Run.Console | Where-Object { $_ -eq 'check passed' }).Count | Should -Be $(if ($Stops) { 0 } else { 1 })
    }

    It 'names the version found and the version needed when it stops' {
        $Line = 'ERROR: This tool needs PowerShell 7.2 or later. This is PowerShell {0}. The run stopped before creating or writing any file (exit 1).' -f $Version
        @($script:Run.Console | Where-Object { $_ -eq $Line }).Count | Should -Be $(if ($Stops) { 1 } else { 0 }) -Because $script:Text
    }

    It 'gives the command that upgrades PowerShell there, and no other' {
        $All = @('winget install --id Microsoft.PowerShell --source winget', 'winget upgrade --id Microsoft.PowerShell', 'brew update && brew upgrade powershell', 'sudo apt-get update && sudo apt-get install -y powershell', 'sudo dnf upgrade -y powershell')
        foreach ($Command in $All)
        {
            $Shown = @($script:Run.Console | Where-Object { $_.EndsWith(': ' + $Command) }).Count
            $Shown | Should -Be $(if ($Commands -contains $Command) { 1 } else { 0 }) -Because $Command
        }
    }

    It 'points to the install page and says to run the same command again when it stops' {
        @($script:Run.Console | Where-Object { $_ -eq '  Other ways to install it: https://learn.microsoft.com/powershell/scripting/install/installing-powershell' }).Count | Should -Be $(if ($Stops) { 1 } else { 0 })
        @($script:Run.Console | Where-Object { $_ -eq '  Then open the new PowerShell (pwsh) and run the same command again.' }).Count | Should -Be $(if ($Stops) { 1 } else { 0 })
    }
}
