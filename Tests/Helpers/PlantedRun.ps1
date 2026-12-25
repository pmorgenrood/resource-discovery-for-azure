# Whole direct runs of ResourceInventory.ps1 with one change put into a copy of the
# scripts, for the tests of a run that meets an error or a full disk.
# Dot-source it in BeforeAll. The run itself is Tests/Helpers/InnerRunHarness.ps1 in a
# child pwsh: offline, placeholder ids and generic names only.

# A copy of the scripts a run needs, in a new folder: the paths of the folder and of the copy.
function New-PlantedRunFolder
{
    $RepoRoot = Join-Path -Path $PSScriptRoot -ChildPath '../..' | Resolve-Path | Select-Object -ExpandProperty Path
    $WorkDir = Join-Path ([System.IO.Path]::GetTempPath()) ('PlantedRun_' + [guid]::NewGuid().ToString('N'))
    $Tree = Join-Path $WorkDir 'tree'
    $null = New-Item -ItemType Directory -Path $Tree -Force
    foreach ($Item in @('ResourceInventory.ps1', 'Version.json', 'Functions', 'Extension', 'Services'))
    {
        Copy-Item -LiteralPath (Join-Path $RepoRoot $Item) -Destination $Tree -Recurse -Force
    }
    return [pscustomobject]@{ RepoRoot = $RepoRoot; WorkDir = $WorkDir; Tree = $Tree; Pwsh = (Get-Process -Id $PID).Path }
}

# Runs the copy with $Find, which must be in $File once, replaced by $Replace ($Find empty:
# as it is), and puts $File back. $More are further arguments of the harness. -AsCommand
# starts the script from a command text (pwsh -Command), as a person at a prompt or a
# scheduler does: no script file calls it.
function Invoke-PlantedRun
{
    param($Folder, [string]$File = 'ResourceInventory.ps1', [string]$Find, [string]$Replace, [string[]]$More = @(), [switch]$AsCommand)
    $Path = Join-Path $Folder.Tree $File
    $Text = [System.IO.File]::ReadAllText((Join-Path $Folder.RepoRoot $File))
    if ($Find)
    {
        $At = $Text.IndexOf($Find, [System.StringComparison]::Ordinal)
        if ($At -lt 0 -or $Text.IndexOf($Find, $At + 1, [System.StringComparison]::Ordinal) -ge 0) { throw "This text is not in ${File} once: $Find" }
        [System.IO.File]::WriteAllText($Path, $Text.Substring(0, $At) + $Replace + $Text.Substring($At + $Find.Length))
    }
    $Out = Join-Path $Folder.WorkDir ('out_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
    $null = New-Item -ItemType Directory -Path $Out -Force
    try
    {
        $ArgList = @($Folder.Pwsh, '-NoProfile', '-NonInteractive', '-File', (Join-Path $PSScriptRoot 'InnerRunHarness.ps1'), '-Tree', $Folder.Tree, '-Out', $Out) + $More
        if ($AsCommand)
        {
            # A command text has no $PSScriptRoot, so the harness gets its folder as text.
            $Command = "& ([scriptblock]::Create([System.IO.File]::ReadAllText('{0}/InnerRunHarness.ps1').Replace('`$PSScriptRoot', '''{0}'''))) -Tree '{1}' -Out '{2}' {3}; exit `$LASTEXITCODE" -f $PSScriptRoot, $Folder.Tree, $Out, ($More -join ' ')
            $ArgList = @($Folder.Pwsh, '-NoProfile', '-NonInteractive', '-Command', $Command)
        }
        # A process over its file size limit is ended by a signal unless it ignores it.
        $Console = @(& bash -c 'trap "" XFSZ; exec "$@"' run $ArgList 2>&1 | ForEach-Object { [string]$_ })
        $Code = $LASTEXITCODE
    }
    finally { [System.IO.File]::WriteAllText($Path, $Text) }
    $Lines = @($Console | ForEach-Object { $_.TrimEnd() } | Where-Object { $_ })
    $ErrorLog = @(Get-ChildItem -LiteralPath $Out -Filter 'ErrorLog_*.log' -File)
    return [pscustomobject]@{
        Exit     = $Code
        Console  = ($Lines -join "`n")
        Last     = $(if ($Lines.Count -gt 0) { $Lines[-1] } else { '' })
        Out      = $Out
        Zips     = @(Get-ChildItem -LiteralPath $Out -Filter 'ResourcesReport_*.zip' -File)
        Csv      = @(Get-ChildItem -LiteralPath $Out -Filter 'Consumption_*.csv' -File | ForEach-Object {
                # A test can take the right to read it from the run.
                [System.IO.File]::SetUnixFileMode($_.FullName, [System.IO.UnixFileMode]'UserRead, UserWrite')
                Import-Csv -LiteralPath $_.FullName
            })
        ErrorLog = $(if ($ErrorLog.Count -gt 0) { [System.IO.File]::ReadAllText($ErrorLog[0].FullName) } else { '' })
    }
}
