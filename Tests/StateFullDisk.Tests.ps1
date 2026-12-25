# Tests of every write of a resume state file, of a stream summary and of
# RunSummary.log on a disk that is full: the file that was there stays as it is,
# the reason is on the screen, and no temporary file is left.
#
# The disk is stood in for by the size limit of the process (prlimit): the system
# itself cuts the file at 1024 bytes and refuses the rest, as a disk that fills up
# does. Linux only.
#
# Run with: Invoke-Pester ./Tests/StateFullDisk.Tests.ps1 -Output Detailed

BeforeDiscovery {
    $script:HasSizeLimit = $IsLinux -and [bool](Get-Command -Name prlimit -CommandType Application -ErrorAction Ignore) -and [bool](Get-Command -Name bash -CommandType Application -ErrorAction Ignore)
}

Describe 'A write of a state file on a full disk' -Skip:(-not $script:HasSizeLimit) {
    BeforeAll {
        $script:Root = Split-Path $PSScriptRoot -Parent
        $script:Probe = Join-Path $TestDrive 'probe.ps1'
        @'
param([string]$Root, [string]$Folder, [string]$Case)
. (Join-Path $Root 'Functions/Common.Functions.ps1')
. (Join-Path $Root 'Functions/RunAllSubscriptions.Functions.ps1')
$TenantID = 't'; $StreamId = 0; $RunId = 'run-1'; $Tag = '[stream-0]'
$script:ResumeStateSaveFailed = $false
# Between 1024 bytes, where the file is cut, and the 4096 bytes Set-Content holds back until it closes the file.
$Ids = @(1..40 | ForEach-Object { '{0:d36}' -f $_ })
$State = Join-Path $Folder '.resume-state-t.json'
$Stream = Join-Path $Folder '.resume-state-t-stream-0.json'
$Only = Get-ResumeStatePath -InventoryRoot $Folder -Tenant 't' -Stream 'summary-run-1'
$Record = [pscustomobject]@{ RunId = 'run-2'; NewRun = $false; Info = (New-ResumeRunInfo -StartedAt ([datetime]::UtcNow) -Settings ([ordered]@{ Obfuscate = $false }) -Window ([pscustomobject]@{ Start = [datetime]::UtcNow.AddDays(-30); End = [datetime]::UtcNow })) }
$Path = @{ Summary = $Only; Stream = $Stream; Completions = $Stream }[$Case] ?? $State
switch ($Path)
{
    $State { Save-CompletedSubscriptionIds -Path $State -Tenant 't' -Ids $Ids[0..29] -FailedAttempts @() -Reports @() -RunId 'run-1' }
    $Stream { Write-StreamState -Path $Stream -Completed $Ids[0..29] }
    $Only { [System.IO.File]::WriteAllText($Only, '{"Completed":["old"]}') }
}
$Before = [Convert]::ToBase64String([System.IO.File]::ReadAllBytes($Path))
$Save = @{
    Save        = { Save-CompletedSubscriptionIds -Path $State -Tenant 't' -Ids $Ids -FailedAttempts @() -Reports @() -RunId 'run-1' -PassThru }
    RetryList   = { Update-ResumeStateRetryList -Path $State -Tenant 't' -Ids $Ids -FailedAttempts @() }
    Start       = { Write-StartOfRunId -Path $State -Tenant 't' -Record $Record -Ids $Ids }
    Stream      = { Write-StreamState -Path $Stream -Completed $Ids }
    Summary     = { Save-StreamSummaryOnlyState -InventoryRoot $Folder -Tenant 't' -RunId 'run-1' -CompletedIds $Ids }
}[$Case]
$null = & prlimit --pid $PID '--fsize=1024:'
$Said = @(& $Save 6>&1 2>&1)
$null = & prlimit --pid $PID '--fsize=unlimited:'
[ordered]@{
    Kept   = [Convert]::ToBase64String([System.IO.File]::ReadAllBytes($Path)) -eq $Before
    Temp   = @([System.IO.Directory]::GetFiles($Folder, '*.tmp')).Count
    Said   = @($Said | Where-Object { $_ -is [System.Management.Automation.InformationRecord] } | ForEach-Object { [string]$_ })
    Errors = @($Said | Where-Object { $_ -is [System.Management.Automation.ErrorRecord] }).Count
    Gave   = @($Said | Where-Object { $_ -is [bool] -or $_ -is [string] } | ForEach-Object { [string]$_ })
    Flag   = [bool]$script:ResumeStateSaveFailed
    Saved  = [bool](Test-ResumeStateSaved -Path $State -Tenant 't' -Ids $Ids)
} | ConvertTo-Json -Compress
'@ | Set-Content -LiteralPath $script:Probe -Encoding utf8
        # A process over the limit is ended by a signal unless it ignores it, as a write to a full disk gives an error only.
        function script:Invoke-Limited { param([string[]]$Arguments) & bash -c 'trap "" XFSZ; exec "$@"' probe (Get-Process -Id $PID).Path -NoProfile -NonInteractive @Arguments }
    }

    It 'keeps the state it had, says why and leaves no temporary file: <Case>' -ForEach @(
        @{ Case = 'Save'; Line = 'WARNING: Failed to persist resume state to *'; Flag = $true; Gave = @('False') }
        @{ Case = 'RetryList'; Line = 'WARNING: Failed to persist resume state to *'; Flag = $true; Gave = @() }
        @{ Case = 'Start'; Line = 'WARNING: The write of the resume state file * at the start of this run failed: *'; Flag = $true; Gave = @() }
        @{ Case = 'Stream'; Line = '`[stream-0`] WARNING: failed to persist stream state to *'; Flag = $false; Gave = @() }
        @{ Case = 'Summary'; Line = 'WARNING: Failed to write the stream resume state file *'; Flag = $false; Gave = @() }
    ) {
        $Folder = Join-Path $TestDrive $Case
        $null = [System.IO.Directory]::CreateDirectory($Folder)
        $Out = @(script:Invoke-Limited @('-File', $script:Probe, '-Root', $script:Root, '-Folder', $Folder, '-Case', $Case))
        $Read = $Out[-1] | ConvertFrom-Json
        $Read.Kept | Should -BeTrue -Because ($Out -join "`n")
        $Read.Temp | Should -Be 0
        @($Read.Said | Where-Object { $_ -like $Line -and $_ -like '*file length was too large*' }).Count | Should -Be 1 -Because ($Read.Said -join "`n")
        $Read.Errors | Should -Be 0
        @($Read.Gave) | Should -Be $Gave
        $Read.Flag | Should -Be $Flag
        $Read.Saved | Should -BeFalse -Because 'a save that failed is not counted as saved'
    }

    It 'a run that cannot write RunSummary.log says why, and does not add a cut one to the zip' {
        $LogProbe = Join-Path $TestDrive 'log-probe.ps1'
        @'
param([string]$Root, [string]$Folder)
. (Join-Path $Root 'Functions/Common.Functions.ps1')
# The statement of the wrapper that writes the file, with the catch it is in.
$Ast = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $Root 'Run-AllSubscriptions.ps1'), [ref]$null, [ref]$null)
$Name = $Ast.Find({ param($Node) $Node -is [System.Management.Automation.Language.StringConstantExpressionAst] -and $Node.Value -ceq 'RunSummary.log' }, $true)
$Write = $Name
while ($Write.Parent -isnot [System.Management.Automation.Language.StatementBlockAst]) { $Write = $Write.Parent }
$Try = $Write.Parent.Parent
$Step = [scriptblock]::Create(('try {{ {0}; "added" }} {1}' -f $Write.Extent.Text, $Try.CatchClauses[0].Extent.Text))
$BundleStage = $Folder
# Between 1024 bytes, where the file is cut, and the 4096 bytes Out-File holds back until it closes the file.
$RunSummaryLines = @(1..40 | ForEach-Object { '{0:d36}' -f $_ })
$null = $BundleStage, $RunSummaryLines
$null = & prlimit --pid $PID '--fsize=1024:'
$Said = @(. $Step 6>&1 2>&1 | ForEach-Object { [string]$_ })
$null = & prlimit --pid $PID '--fsize=unlimited:'
ConvertTo-Json -Compress -InputObject $Said
'@ | Set-Content -LiteralPath $LogProbe -Encoding utf8
        $Folder = Join-Path $TestDrive 'log'
        $null = [System.IO.Directory]::CreateDirectory($Folder)
        $Out = @(script:Invoke-Limited @('-File', $LogProbe, '-Root', $script:Root, '-Folder', $Folder))
        $Said = @($Out[-1] | ConvertFrom-Json)
        $Said.Count | Should -Be 1 -Because ($Out -join "`n")
        $Said[0] | Should -BeLike 'WARNING: Could not fold run-summary / main-summary into the consolidated zip: *file length was too large*'
    }

    It 'a stream that cannot write its summary says so and ends with exit code 1' {
        # /dev/full answers every write with "no space left".
        $Out = @(& (Get-Process -Id $PID).Path -NoProfile -NonInteractive -File (Join-Path $script:Root 'Run-AllSubscriptions.Stream.ps1') -StreamId 0 -TenantID 't' -InventoryRoot $TestDrive -ScriptRoot $script:Root -AzContextPath (Join-Path $TestDrive 'none.json') -StreamSummaryPath '/dev/full' -StreamFailuresPath (Join-Path $TestDrive 'failures.log') -RunId 'run-1')
        $LASTEXITCODE | Should -Be 1 -Because ($Out -join "`n")
        @($Out | Where-Object { $_ -like '*FATAL: could not write stream summary to /dev/full: No space left on device*' }).Count | Should -Be 1 -Because ($Out -join "`n")
    }
}
