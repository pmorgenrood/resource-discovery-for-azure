# Requires -Modules Pester
# =============================================================================
# StreamMemoryPlan.Tests.ps1
#
# How many subscriptions Run-AllSubscriptions.ps1 processes at the same time
# when -ParallelStreams is not given: Get-RdaPlannedStreamCount
# (Functions/RunAllSubscriptions.Functions.ps1), from the CPU count and the
# memory of the machine, or of the container when that has a lower limit.
#
# WHY THIS TEST EXISTS
# --------------------
# Each stream is a pwsh process of its own. One that collects a subscription
# with tens of thousands of resources needs about 2.3 GB when memory is short.
# A plan that counts less than that per stream starts more streams than the
# memory holds on a machine with many CPUs and little memory, and the operating
# system then ends one of them. The README's stream table gives the same counts.
# In a container the machine's memory is the wrong number: a small container on a
# large machine would get the streams of the large machine. The limit is read
# from made-up files here, laid out as Linux lays them out.
#
# No live Azure. Run with:
#   Invoke-Pester ./Tests/StreamMemoryPlan.Tests.ps1 -Output Detailed
# =============================================================================

BeforeAll {
    $script:RepoRoot = Split-Path $PSScriptRoot -Parent
    . (Join-Path $script:RepoRoot 'Functions/RunAllSubscriptions.Functions.ps1')
}

Describe 'How many streams a machine runs' {

    # RamGB is what the machine reports, a little under its nominal size.
    It 'picks <Streams> on <VCpu> CPUs with <RamGB> GB' -ForEach @(
        @{ VCpu = 1; RamGB = 1.9; Streams = 1 }
        @{ VCpu = 2; RamGB = 3.5; Streams = 1 }
        @{ VCpu = 4; RamGB = 3.8; Streams = 1 }
        @{ VCpu = 4; RamGB = 7.0; Streams = 2 }
        @{ VCpu = 8; RamGB = 7.7; Streams = 2 }
        @{ VCpu = 8; RamGB = 15.4; Streams = 4 }
        @{ VCpu = 16; RamGB = 15.4; Streams = 5 }
        @{ VCpu = 12; RamGB = 31.2; Streams = 6 }
        @{ VCpu = 64; RamGB = 251.0; Streams = 6 }
    ) {
        Get-RdaPlannedStreamCount -VCpu $VCpu -RamGB $RamGB | Should -Be $Streams
    }

    It 'leaves 2 GB for the system and 2.3 GB for every stream beyond the first' {
        foreach ($VCpu in 2, 4, 8, 12, 16, 64)
        {
            foreach ($RamGB in 1..64)
            {
                $Streams = Get-RdaPlannedStreamCount -VCpu $VCpu -RamGB $RamGB
                if ($Streams -gt 1) { (2 + 2.3 * $Streams) | Should -BeLessOrEqual $RamGB -Because ('{0} CPUs, {1} GB' -f $VCpu, $RamGB) }
            }
        }
    }

    It 'goes by the CPU count alone when the memory is not known' {
        Get-RdaPlannedStreamCount -VCpu 8 -RamGB 0 | Should -Be 4
        Get-RdaPlannedStreamCount -VCpu 1 -RamGB 0 | Should -Be 1
    }

    It 'gives the run the planned count for this machine' {
        Mock -CommandName Get-RdaPlannedStreamCount -MockWith { 5 }
        $Plan = Get-RecommendedParallelism
        $Plan.Streams | Should -Be 5
        Should -Invoke -CommandName Get-RdaPlannedStreamCount -Exactly -Times 1 -ParameterFilter { $VCpu -eq $Plan.VCpu -and $RamGB -eq $Plan.RamGB }
    }
}

Describe 'The memory limit of a container' {

    BeforeAll {
        # Writes each file of $Files (path under the root, content) and gives the root.
        function New-ControlTree([hashtable]$Files)
        {
            $script:TreeNumber++
            $Root = Join-Path $TestDrive ('tree{0}' -f $script:TreeNumber)
            foreach ($Path in $Files.Keys)
            {
                $File = Join-Path $Root $Path
                $null = New-Item -ItemType Directory -Path (Split-Path $File -Parent) -Force
                Set-Content -LiteralPath $File -Value $Files[$Path]
            }
            $null = New-Item -ItemType Directory -Path $Root -Force
            return $Root
        }
        $script:TreeNumber = 0
    }

    It 'is read as <Want> GB from <Name>' -ForEach @(
        @{ Name = 'a version 2 container'; Own = '0::/'; Files = @{ 'memory.max' = '4294967296' }; Want = 4 }
        @{ Name = 'a version 2 container with no limit'; Own = '0::/'; Files = @{ 'memory.max' = 'max' }; Want = 0 }
        @{ Name = 'a version 2 group below the root'; Own = '0::/a/b'; Files = @{ 'a/b/memory.max' = '6442450944' }; Want = 6 }
        @{ Name = 'a limit on the group above the own one'; Own = '0::/a/b'; Files = @{ 'a/b/memory.max' = 'max'; 'a/memory.max' = '3221225472' }; Want = 3 }
        @{ Name = 'the smallest of two limits, above the own one'; Own = '0::/a/b'; Files = @{ 'a/b/memory.max' = '8589934592'; 'a/memory.max' = '3221225472' }; Want = 3 }
        @{ Name = 'the smallest of two limits, on the own one'; Own = '0::/a/b'; Files = @{ 'a/b/memory.max' = '3221225472'; 'a/memory.max' = '8589934592' }; Want = 3 }
        @{ Name = 'a version 1 container'; Own = "5:cpu,cpuacct:/`n9:memory:/"; Files = @{ 'memory/memory.limit_in_bytes' = '5368709120' }; Want = 5 }
        @{ Name = 'a version 1 container that sees the group path of its machine'; Own = '9:memory:/docker/abc'; Files = @{ 'memory/memory.limit_in_bytes' = '5368709120' }; Want = 5 }
        @{ Name = 'a version 1 group below the root'; Own = '9:memory:/a/b'; Files = @{ 'memory/a/b/memory.limit_in_bytes' = '2147483648'; 'memory/memory.limit_in_bytes' = '9223372036854771712' }; Want = 2 }
        @{ Name = 'a version 1 container with no limit'; Own = '9:memory:/'; Files = @{ 'memory/memory.limit_in_bytes' = '9223372036854771712' }; Want = 0 }
        @{ Name = 'an own group that names no path'; Own = 'text'; Files = @{ 'memory.max' = '4294967296' }; Want = 4 }
        @{ Name = 'a limit of 0'; Own = '0::/'; Files = @{ 'memory.max' = '0' }; Want = 0 }
        @{ Name = 'a negative limit'; Own = '0::/'; Files = @{ 'memory.max' = '-1' }; Want = 0 }
        @{ Name = 'a limit past the longest whole number'; Own = '0::/'; Files = @{ 'memory.max' = '99999999999999999999999999' }; Want = 0 }
        @{ Name = 'a file with other text'; Own = '0::/'; Files = @{ 'memory.max' = 'four' }; Want = 0 }
        @{ Name = 'an empty file'; Own = '0::/'; Files = @{ 'memory.max' = '' }; Want = 0 }
        @{ Name = 'no file at all'; Own = '0::/a'; Files = @{ }; Want = 0 }
        @{ Name = 'a path that leaves the root'; Own = '0::/../../up'; Files = @{ 'memory.max' = '4294967296' }; Want = 4 }
    ) {
        $Root = New-ControlTree -Files $Files
        $OwnFile = Join-Path (New-ControlTree -Files @{ 'own' = $Own }) 'own'
        Get-RdaContainerMemoryGB -Root $Root -OwnGroupFile $OwnFile | Should -Be $Want
    }

    It 'is read also when the file that names the own group is not there' {
        $Root = New-ControlTree -Files @{ 'memory.max' = '4294967296' }
        Get-RdaContainerMemoryGB -Root $Root -OwnGroupFile (Join-Path $Root 'not-there') | Should -Be 4
    }

    It 'gives a very small limit as more than 0, which would mean not known' {
        $Root = New-ControlTree -Files @{ 'memory.max' = '10485760' }
        Get-RdaContainerMemoryGB -Root $Root -OwnGroupFile (Join-Path $Root 'not-there') | Should -BeGreaterThan 0
    }

    It 'plans with <Want> of the machine and the container: <Name>' -Skip:(-not $IsLinux) -ForEach @(
        @{ Name = 'a small container on a large machine'; Container = 0.5; Want = 'the container' }
        @{ Name = 'a limit above the memory of the machine'; Container = 9999999; Want = 'the machine' }
        @{ Name = 'no limit'; Container = 0; Want = 'the machine' }
    ) {
        $script:ContainerGB = $Container
        Mock -CommandName Get-RdaContainerMemoryGB -MockWith { 0 }
        $Machine = (Get-RecommendedParallelism).RamGB
        $Machine | Should -BeGreaterThan 0.5
        Mock -CommandName Get-RdaContainerMemoryGB -MockWith { $script:ContainerGB }
        (Get-RecommendedParallelism).RamGB | Should -Be $(if ($Want -eq 'the container') { $Container } else { $Machine })
    }

    It 'leaves the plan as it is without a limit when the reading fails' -Skip:(-not $IsLinux) {
        Mock -CommandName Get-RdaContainerMemoryGB -MockWith { 0 }
        $Machine = (Get-RecommendedParallelism).RamGB
        Mock -CommandName Get-RdaContainerMemoryGB -MockWith { throw 'stand-in' }
        (Get-RecommendedParallelism).RamGB | Should -Be $Machine
    }
}

Describe 'The README gives the same counts' {

    BeforeAll {
        $script:Rows = @(Get-Content -LiteralPath (Join-Path $script:RepoRoot 'README.md'))
    }

    It 'recommends the planned count for <Name>' -ForEach @(
        @{ Name = 'Cloud Shell'; Start = '| Cloud Shell ('; VCpu = 2; RamGB = 3.5 }
        @{ Name = '8 GB and 4 cores'; Start = '| Local PowerShell 7, 8 GB RAM'; VCpu = 4; RamGB = 7.7 }
        @{ Name = '16 GB and 8 cores'; Start = '| Local PowerShell 7, 16 GB RAM, 8 cores'; VCpu = 8; RamGB = 15.4 }
        @{ Name = '16 GB and 16 cores'; Start = '| Local PowerShell 7, 16 GB RAM, 16 cores'; VCpu = 16; RamGB = 15.4 }
        @{ Name = '32 GB and 12 cores'; Start = '| Local PowerShell 7, 32 GB RAM'; VCpu = 12; RamGB = 31.2 }
    ) {
        $Row = @($script:Rows | Where-Object { $_.StartsWith($Start) })
        $Row.Count | Should -Be 1
        ($Row[0] -split '\|')[2].Trim() | Should -Be ('**{0}**' -f (Get-RdaPlannedStreamCount -VCpu $VCpu -RamGB $RamGB))
    }

    It 'names the memory to plan for one stream' {
        @($script:Rows | Where-Object { $_.StartsWith('- **RAM.**') -and $_.Contains('Plan for 2.3 GB per stream, plus 2 GB for the operating system') }).Count | Should -Be 1
    }
}
