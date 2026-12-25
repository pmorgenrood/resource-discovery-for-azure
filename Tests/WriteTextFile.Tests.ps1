# Tests of Write-RdaTextFile (Functions/Common.Functions.ps1): it writes the bytes
# Set-Content writes, and throws when the file is not whole on the disk.
#
# The full disk is a real one: /dev/full answers every write with "no space left",
# and a size limit of the process (prlimit) cuts a file as a disk that fills up
# does. Both are on Linux only.
#
# Run with: Invoke-Pester ./Tests/WriteTextFile.Tests.ps1 -Output Detailed

BeforeDiscovery {
    $script:HasFullDevice = $IsLinux -and (Test-Path -LiteralPath '/dev/full')
    $script:HasSizeLimit = $IsLinux -and [bool](Get-Command -Name prlimit -CommandType Application -ErrorAction Ignore) -and [bool](Get-Command -Name bash -CommandType Application -ErrorAction Ignore)
}

BeforeAll {
    $script:Common = Join-Path (Split-Path $PSScriptRoot -Parent) 'Functions/Common.Functions.ps1'
    . $script:Common
}

Describe 'Write-RdaTextFile' {
    It 'writes the bytes Set-Content writes: <Case>' -ForEach @(
        @{ Case = 'an empty text'; Text = '' }
        @{ Case = 'one line'; Text = 'one line' }
        @{ Case = 'letters outside ASCII'; Text = "caf$([char]0xE9) $([char]0x65E5)$([char]0x672C) $([char]::ConvertFromUtf32(0x1F600))" }
        @{ Case = 'half of a surrogate pair'; Text = "a$([char]0xD83D)b" }
        @{ Case = 'line breaks inside'; Text = "a`nb`r`nc`n" }
        @{ Case = 'several lines'; Text = @('a', '', 'b') }
        @{ Case = 'a state as JSON'; Text = ([ordered]@{ TenantID = 't'; Completed = @('a', 'b'); FailedAttempts = @(@{ Id = 'c'; Name = "n$([char]0xE9)" }) } | ConvertTo-Json -Depth 6) }
        @{ Case = 'a text longer than every buffer'; Text = 'abcdefghi ' * 50000 }
    ) {
        $Want = Join-Path $TestDrive 'want.json'
        $Got = Join-Path $TestDrive 'got.json'
        # Longer than most of the texts: none of it may be left.
        'old ' * 200 | Set-Content -LiteralPath $Got -Encoding utf8
        $Text | Set-Content -LiteralPath $Want -Encoding utf8
        Write-RdaTextFile -Path $Got -Text $Text
        [Convert]::ToBase64String([System.IO.File]::ReadAllBytes($Got)) | Should -BeExactly ([Convert]::ToBase64String([System.IO.File]::ReadAllBytes($Want)))
    }

    It 'takes the path as it is and starts a relative one at the PowerShell location' {
        $Folder = Join-Path $TestDrive 'run [1]'
        $null = [System.IO.Directory]::CreateDirectory($Folder)
        Push-Location -LiteralPath $Folder
        try { Write-RdaTextFile -Path 'state [a-b]*.tmp' -Text 'x' }
        finally { Pop-Location }
        [System.IO.File]::ReadAllText([System.IO.Path]::Combine($Folder, 'state [a-b]*.tmp')) | Should -BeExactly ('x' + [Environment]::NewLine)
    } -Skip:$IsWindows

    It 'throws when the folder is not there' {
        $Path = Join-Path $TestDrive 'no-folder/state.tmp'
        { Write-RdaTextFile -Path $Path -Text 'x' } | Should -Throw -ExceptionType ([System.IO.DirectoryNotFoundException])
    }

    It 'throws the reason on a full disk, for a text of <Length> characters, also where errors are not to stop the caller' -Skip:(-not $script:HasFullDevice) -ForEach @(
        @{ Length = 0 }, @{ Length = 20 }, @{ Length = 3000 }, @{ Length = 20000 }
    ) {
        foreach ($Preference in 'Stop', 'Continue', 'SilentlyContinue')
        {
            $ErrorActionPreference = $Preference
            $Reason = 'no error'
            try { Write-RdaTextFile -Path '/dev/full' -Text ('x' * $Length) } catch { $Reason = $_.Exception.Message }
            $Reason | Should -BeLike 'No space left on device*' -Because $Preference
        }
    }

    It 'throws when the disk has room for a part of the text only, and leaves the file closed' -Skip:(-not $script:HasSizeLimit) {
        $Probe = Join-Path $TestDrive 'probe.ps1'
        @'
param([string]$Common, [string]$Path)
. $Common
Write-RdaTextFile -Path $Path -Text 'a'
$Result = [ordered]@{}
$null = & prlimit --pid $PID '--fsize=1024:'
$Result.Error = try { Write-RdaTextFile -Path $Path -Text ('x' * 3000); 'no error' } catch { $_.Exception.GetType().Name }
$null = & prlimit --pid $PID '--fsize=unlimited:'
$Result.Length = ([System.IO.FileInfo]::new($Path)).Length
[System.IO.File]::Open($Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None).Dispose()
$Result.Closed = $true
$Result | ConvertTo-Json -Compress
'@ | Set-Content -LiteralPath $Probe -Encoding utf8
        # A process over the limit is ended by a signal unless it ignores it, as a write to a full disk gives an error only.
        $Out = & bash -c 'trap "" XFSZ; exec "$@"' probe ([Environment]::ProcessPath ?? (Get-Process -Id $PID).Path) -NoProfile -NonInteractive -File $Probe -Common $script:Common -Path (Join-Path $TestDrive 'cut.tmp')
        $Read = $Out | ConvertFrom-Json
        $Read.Error | Should -Not -Be 'no error'
        $Read.Length | Should -Be 1024
        $Read.Closed | Should -BeTrue
    }
}
