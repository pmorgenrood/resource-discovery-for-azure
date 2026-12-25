# Requires -Modules Pester
# =============================================================================
# StreamMemoryPlan.Tests.ps1
#
# How many subscriptions Run-AllSubscriptions.ps1 processes at the same time
# when -ParallelStreams is not given: Get-RdaPlannedStreamCount
# (Functions/RunAllSubscriptions.Functions.ps1), from the CPU count and the
# memory of the machine.
#
# WHY THIS TEST EXISTS
# --------------------
# Each stream is a pwsh process of its own. One that collects a subscription
# with tens of thousands of resources needs about 2.3 GB when memory is short.
# A plan that counts less than that per stream starts more streams than the
# memory holds on a machine with many CPUs and little memory, and the operating
# system then ends one of them. The README's stream table gives the same counts.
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
