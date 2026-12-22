# The version line and the update check
# Run with: Invoke-Pester ./Tests/VersionCheck.Tests.ps1 -Output Detailed
#
# WHY THIS TEST EXISTS
# --------------------
# A run prints its version once, and checks Version.json on GitHub for a newer
# one. Two copies of the tool print the same version number, so the version
# line also names the build: the commit the folder is checked out at, read from
# the files of its git clone (Get-RdaLocalBuild), or a note that the folder is
# not a git clone. The update check reads Version.json from the copy of the
# tool its users get, and a newer version's advice names that copy's page.
#
# CheckVersion, Get-RdaLocalBuild and the statement of Variables that sets the
# address are lifted from ResourceInventory.ps1's AST and run as written. The
# web request is a Pester mock of New-Object, and the build a Pester mock of
# Get-RdaLocalBuild in the update check; the git clones are made-up folders
# under TestDrive. No network. Pester mocks only a command it can find, so
# Write-Log is an empty stand-in when no other is loaded: the file then runs
# on its own, or first, in a fresh pwsh.

BeforeAll {
    # Only a stand-in this file makes is removed in AfterAll, so a later test file in the same session
    # reads the real command.
    $script:MadeWriteLog = $false
    if (-not (Get-Command -Name Write-Log -ErrorAction SilentlyContinue))
    {
        function global:Write-Log { param([string]$Message, [string]$Severity, [switch]$NoConsole, [switch]$ToDebugLog) }
        $script:MadeWriteLog = $true
    }

    $script:RepoRoot = Split-Path $PSScriptRoot -Parent
    $ParseErrors = $null
    $script:Ast = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $script:RepoRoot 'ResourceInventory.ps1'), [ref]$null, [ref]$ParseErrors)
    if ($ParseErrors) { throw ('ResourceInventory.ps1 does not parse: ' + [string]$ParseErrors[0].Message) }

    # Each function is lifted when the script has it; a test of one it lacks fails on its own.
    foreach ($Name in 'Get-RdaLocalBuild', 'CheckVersion')
    {
        $Fn = @($script:Ast.FindAll({ param($N) $N -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $N.Name -eq $Name }, $true))
        if ($Fn.Count -eq 1) { . ([scriptblock]::Create($Fn[0].Extent.Text)) }
    }
    $Variables = @($script:Ast.FindAll({ param($N) $N -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $N.Name -eq 'Variables' }, $true))
    if ($Variables.Count -ne 1) { throw 'Variables was not found in ResourceInventory.ps1.' }
    $Assignments = @($Variables[0].Body.FindAll({ param($N) $N -is [System.Management.Automation.Language.AssignmentStatementAst] }, $true))
    $script:RawRepoText = @($Assignments | Where-Object { $_.Left.Extent.Text -ceq '$Global:RawRepo' } | ForEach-Object { $_.Extent.Text })
    $CheckVersion = @($script:Ast.FindAll({ param($N) $N -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $N.Name -eq 'CheckVersion' }, $true))
    $script:BuildCallText = @($CheckVersion | ForEach-Object { $_.Body.FindAll({ param($N) $N -is [System.Management.Automation.Language.CommandAst] -and $N.GetCommandName() -eq 'Get-RdaLocalBuild' }, $true) } | ForEach-Object { $_.Extent.Text })

    # A made-up commit id, and a git folder that holds it the way a clone does.
    $script:Commit = '0123456789abcdef0123456789abcdef01234567'
    function script:New-TestGitFolder
    {
        param([string]$Name)
        $Root = Join-Path $TestDrive $Name
        New-Item -ItemType Directory -Path (Join-Path $Root '.git/refs/heads') -Force | Out-Null
        $Root
    }

    $script:Saved = @{
        Session = Get-Variable -Name RdaSessionInitialized -Scope Global -ErrorAction SilentlyContinue
        Version = Get-Variable -Name Version -Scope Global -ErrorAction SilentlyContinue
        RawRepo = Get-Variable -Name RawRepo -Scope Global -ErrorAction SilentlyContinue
    }
}

AfterAll {
    foreach ($Pair in @(@('Session', 'RdaSessionInitialized'), @('Version', 'Version'), @('RawRepo', 'RawRepo')))
    {
        if ($script:Saved[$Pair[0]]) { Set-Variable -Name $Pair[1] -Scope Global -Value $script:Saved[$Pair[0]].Value }
        else { Remove-Variable -Name $Pair[1] -Scope Global -ErrorAction SilentlyContinue }
    }
    if ($script:MadeWriteLog) { Remove-Item -LiteralPath Function:\Write-Log -ErrorAction SilentlyContinue }
}

Describe 'The update check' {
    BeforeAll {
        $script:RawRepoText | Should -HaveCount 1
        . ([scriptblock]::Create($script:RawRepoText[0]))
        $script:RawRepo = $Global:RawRepo
    }

    BeforeEach {
        $Global:RdaSessionInitialized = $false
        $Global:Version = '3.2.4'
        $script:Lines = [System.Collections.Generic.List[string]]::new()
        $Global:RdaTestAskedUrl = $null
        Mock Write-Log { $script:Lines.Add([string]$Message) }
        Mock Get-RdaLocalBuild { '0123456789ab' }
        Mock New-Object -ParameterFilter { $TypeName -eq 'System.Net.WebClient' } -MockWith {
            $Client = [pscustomobject]@{}
            $Client | Add-Member -MemberType ScriptMethod -Name DownloadString -Value { param($Url) $Global:RdaTestAskedUrl = $Url; $Global:RdaTestVersionJson }
            $Client
        }
    }

    AfterEach {
        Remove-Variable -Name RdaTestAskedUrl, RdaTestVersionJson -Scope Global -ErrorAction SilentlyContinue
    }

    It 'reads Version.json from the main branch of the copy its users get' {
        $script:RawRepo | Should -BeExactly 'https://raw.githubusercontent.com/pmorgenrood/resource-discovery-for-azure/main'
        $Global:RdaTestVersionJson = '{ "MajorVersion": "3", "MinorVersion": "2", "BuildVersion": "4" }'
        CheckVersion
        $Global:RdaTestAskedUrl | Should -BeExactly 'https://raw.githubusercontent.com/pmorgenrood/resource-discovery-for-azure/main/Version.json'
    }

    It 'names that copy''s page, and no other, when a newer version is there' {
        $Global:RdaTestVersionJson = '{ "MajorVersion": "9", "MinorVersion": "0", "BuildVersion": "0" }'
        CheckVersion
        $Newer = @($script:Lines | Where-Object { $_.StartsWith('A newer version (9.0.0) is available', [System.StringComparison]::Ordinal) })
        $Newer | Should -HaveCount 1
        $Newer[0] | Should -BeLike '*Consider updating: https://github.com/pmorgenrood/resource-discovery-for-azure'
        ($script:Lines -join "`n") | Should -Not -Match 'awslabs'
    }

    It 'prints the version with its build' {
        $Global:RdaTestVersionJson = '{ "MajorVersion": "3", "MinorVersion": "2", "BuildVersion": "4" }'
        CheckVersion
        @($script:Lines | Where-Object { $_.StartsWith('Version: ', [System.StringComparison]::Ordinal) }) | Should -Be @('Version: 3.2.4 (build 0123456789ab)')
        Should -Invoke Get-RdaLocalBuild -Times 1 -Exactly
    }

    It 'reads the build from the folder of ResourceInventory.ps1' {
        $script:BuildCallText | Should -Be @('Get-RdaLocalBuild -Root $PSScriptRoot')
    }
}

Describe 'The README' {
    It 'tells users to clone the copy the update check reads' {
        $Clone = @(Get-Content -LiteralPath (Join-Path $script:RepoRoot 'README.md') | Where-Object { $_.StartsWith('git clone ', [System.StringComparison]::Ordinal) })
        $Clone | Should -Be @('git clone https://github.com/pmorgenrood/resource-discovery-for-azure.git', 'git clone https://github.com/pmorgenrood/resource-discovery-for-azure.git')
    }
}

Describe 'Get-RdaLocalBuild' {
    It 'reads the commit of the branch a clone is on' {
        $Root = New-TestGitFolder 'branch'
        Set-Content -LiteralPath (Join-Path $Root '.git/HEAD') -Value 'ref: refs/heads/main'
        Set-Content -LiteralPath (Join-Path $Root '.git/refs/heads/main') -Value $script:Commit
        Get-RdaLocalBuild -Root $Root | Should -BeExactly '0123456789ab'
    }

    It 'reads a branch that is only in packed-refs' {
        $Root = New-TestGitFolder 'packed'
        Set-Content -LiteralPath (Join-Path $Root '.git/HEAD') -Value 'ref: refs/heads/main'
        Set-Content -LiteralPath (Join-Path $Root '.git/packed-refs') -Value @('# pack-refs with: peeled fully-peeled sorted', ('fedcba9876543210fedcba9876543210fedcba98 refs/heads/other'), ($script:Commit + ' refs/heads/main'))
        Get-RdaLocalBuild -Root $Root | Should -BeExactly '0123456789ab'
    }

    It 'reads the commit of a checkout that is on no branch' {
        $Root = New-TestGitFolder 'detached'
        Set-Content -LiteralPath (Join-Path $Root '.git/HEAD') -Value $script:Commit
        Get-RdaLocalBuild -Root $Root | Should -BeExactly '0123456789ab'
    }

    It 'reads a worktree, whose .git file names its folder, and the branches of its clone' {
        $Clone = New-TestGitFolder 'clone'
        Set-Content -LiteralPath (Join-Path $Clone '.git/refs/heads/topic') -Value $script:Commit
        $Own = Join-Path $Clone '.git/worktrees/tree1'
        New-Item -ItemType Directory -Path $Own -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $Own 'HEAD') -Value 'ref: refs/heads/topic'
        Set-Content -LiteralPath (Join-Path $Own 'commondir') -Value '../..'
        $Tree = Join-Path $TestDrive 'tree1'
        New-Item -ItemType Directory -Path $Tree -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $Tree '.git') -Value ('gitdir: ' + $Own)
        Get-RdaLocalBuild -Root $Tree | Should -BeExactly '0123456789ab'
    }

    It 'says so for a folder that is not a git clone' {
        $Root = Join-Path $TestDrive 'zip-copy'
        New-Item -ItemType Directory -Path $Root -Force | Out-Null
        Get-RdaLocalBuild -Root $Root | Should -BeExactly 'not known: this folder is not a git clone'
        Set-Content -LiteralPath (Join-Path $Root '.git') -Value 'not a pointer'
        Get-RdaLocalBuild -Root $Root | Should -BeExactly 'not known: this folder is not a git clone'
    }

    It 'says so for a clone whose branch holds no commit' {
        $Root = New-TestGitFolder 'unborn'
        Set-Content -LiteralPath (Join-Path $Root '.git/HEAD') -Value 'ref: refs/heads/main'
        Get-RdaLocalBuild -Root $Root | Should -BeExactly 'not known: the git clone of this folder names no commit'
    }

    It 'says so for a git clone whose files cannot be read' {
        # HEAD is a folder, so reading it as a file fails; a .git file names a folder that is not there.
        $Root = New-TestGitFolder 'unreadable'
        New-Item -ItemType Directory -Path (Join-Path $Root '.git/HEAD') -Force | Out-Null
        Get-RdaLocalBuild -Root $Root | Should -BeExactly 'not known: the git files of this folder could not be read'
        $Tree = Join-Path $TestDrive 'gone-worktree'
        New-Item -ItemType Directory -Path $Tree -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $Tree '.git') -Value ('gitdir: ' + (Join-Path $TestDrive 'no-such-folder'))
        Get-RdaLocalBuild -Root $Tree | Should -BeExactly 'not known: the git files of this folder could not be read'
    }

    It 'gives the commit git gives for this test''s own folder, when it is a git clone and git is here' {
        $Git = Get-Command -Name git -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($null -eq $Git -or -not (Test-Path -LiteralPath (Join-Path $script:RepoRoot '.git'))) { Set-ItResult -Skipped -Because 'no git program or no git clone here'; return }
        $Expected = [string](& $Git.Source -C $script:RepoRoot rev-parse HEAD)
        Get-RdaLocalBuild -Root $script:RepoRoot | Should -BeExactly $Expected.Trim().Substring(0, 12)
    }
}
