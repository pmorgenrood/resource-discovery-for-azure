#Requires -Version 7.2
# Pester 5 tests for the helpers of Invoke-RdaBeforeAfter.ps1 (code download, Azure CLI scan, zip counts), on fake zips.
# Run: pwsh -NoProfile -NonInteractive -Command "Invoke-Pester -Path ./Tests/Invoke-RdaBeforeAfterHelpers.Tests.ps1 -Output Detailed"

BeforeAll {
    $script:Root = Split-Path -Parent $PSScriptRoot
    $script:Customer = Join-Path $Root 'Invoke-RdaBeforeAfter.ps1'
    $script:Pwsh = (Get-Process -Id $PID).Path
    Add-Type -AssemblyName System.IO.Compression
    Add-Type -AssemblyName System.IO.Compression.FileSystem

    $script:S1 = '11111111-1111-1111-1111-111111111111'

    function Get-FakeId([string]$Type, [string]$Name, [string]$Rg = 'rg1', [string]$Sub = $script:S1)
    {
        return "/subscriptions/$Sub/resourceGroups/$Rg/providers/$Type/$Name"
    }

    # A fake run: inventory sections, consumption rows, metrics rows.
    function Get-FakeRun
    {
        param([switch]$Masked, [int]$Vms = 2, [int]$Disks = 1, [int]$ConsRows = 3, [int]$Metrics = 2,
            [switch]$NegativeQuantity, [switch]$DropConsLink, [switch]$CloudServiceRoles, [string]$Salt = 'a',
            [switch]$SwapOneVm, [double]$Qty = 1.5, [string[]]$Header, [string[]]$FailedCollector = @())
        $Sub = if ($Masked) { "prod_sub-$Salt" } else { $script:S1 }
        $Rg = if ($Masked) { "prod_rg-$Salt" } else { 'rg1' }
        $VmIds = @(for ($i = 1; $i -le $Vms; $i++) { $N = if ($Masked) { "prod_vm$i-$Salt" } else { "vm$i" }; if ($SwapOneVm -and $i -eq 1) { $N = 'vmX' }; Get-FakeId -Type 'Microsoft.Compute/virtualMachines' -Name $N -Rg $Rg -Sub $Sub })
        $DiskIds = @(for ($i = 1; $i -le $Disks; $i++) { $N = if ($Masked) { "nonprod_d$i-$Salt" } else { "d$i" }; Get-FakeId -Type 'Microsoft.Compute/disks' -Name $N -Rg $Rg -Sub $Sub })
        $Inv = [ordered]@{
            Version = '3.2.3'
            VirtualMachines = @($VmIds | ForEach-Object { [ordered]@{ ID = $_; Name = ($_ -split '/')[-1]; Subscription = $Sub; ResourceGroup = $Rg; SKU = 'Standard_B2s'; CPU = 2 } })
            VMDisk = @($DiskIds | ForEach-Object { [ordered]@{ ID = $_; Name = ($_ -split '/')[-1]; Subscription = $Sub; ResourceGroup = $Rg; SKU = 'Premium_LRS' } })
            CloudServices = @(if ($CloudServiceRoles) { 1..3 | ForEach-Object { [ordered]@{ ID = (Get-FakeId -Type 'Microsoft.Compute/cloudServices' -Name $(if ($Masked) { "prod_cs-$Salt" } else { 'cs1' }) -Rg $Rg -Sub $Sub); Name = 'cs1'; Subscription = $Sub; ResourceGroup = $Rg } } } else { [ordered]@{ ID = (Get-FakeId -Type 'Microsoft.Compute/cloudServices' -Name $(if ($Masked) { "prod_cs-$Salt" } else { 'cs1' }) -Rg $Rg -Sub $Sub); Name = 'cs1'; Subscription = $Sub; ResourceGroup = $Rg } })
            PublicIP = @()
        }
        $Hdr = if ($Header) { $Header } else { @('InstanceData', 'MeterCategory', 'MeterId', 'MeterName', 'MeterSubCategory', 'Quantity', 'UsageStartTime', 'UsageEndTime', 'ResourceId') }
        $Lines = [System.Collections.Generic.List[string]]::new()
        $Lines.Add(($Hdr | ForEach-Object { '"' + $_ + '"' }) -join ',')
        for ($i = 0; $i -lt $ConsRows; $i++)
        {
            $Rid = if ($DropConsLink) { Get-FakeId -Type 'Microsoft.Compute/virtualMachines' -Name $(if ($Masked) { "prod_gone-$Salt" } else { 'gone' }) -Rg $Rg -Sub $Sub } else { $VmIds[$i % $VmIds.Count] }
            $Q = if ($NegativeQuantity -and $i -eq 0) { -1 } else { $Qty }
            $Vals = @{ InstanceData = '{"a":1,"b":"x, y"}'; MeterCategory = $(if ($i % 2) { 'Storage' } else { 'Virtual Machines' }); MeterId = "m$i"; Quantity = ([string]$Q); UsageStartTime = '2026-10-01T00:00:00Z'; UsageEndTime = '2026-10-31T00:00:00Z'; ResourceId = $Rid; Cost = '0.5' }
            $Lines.Add(($Hdr | ForEach-Object { '"' + ([string]$Vals[$_]).Replace('"', '""') + '"' }) -join ',')
        }
        $Met = @{ Metrics = @(for ($i = 0; $i -lt $Metrics; $i++) { [ordered]@{ ID = $VmIds[$i % $VmIds.Count]; Name = ($VmIds[$i % $VmIds.Count] -split '/')[-1]; Subscription = $Sub; ResourceGroup = $Rg; Service = 'VM'; Metric = 'Percentage CPU'; MetricAggregate = 'Average'; MetricValue = 1.5; MetricCount = 10; MetricPercentile = 2.0; MetricError = $false; MetricSeries = @(1.5, 2.0) } }) }
        $Diag = @('Resource Discovery for Azure - diagnostics', '', ('Collector failures: {0}' -f $FailedCollector.Count)) + @($FailedCollector | ForEach-Object { '  [sub <guid>] {0}: Cannot convert null to type "System.DateTime".' -f $_ }) + @('', 'Metrics auth-skipped subscriptions: 0', '', 'Consumption failed/incomplete subscriptions: 0')
        if ($FailedCollector -contains 'VMDisk') { $Inv.VMDisk = @() }
        return [pscustomobject]@{ Inventory = ($Inv | ConvertTo-Json -Depth 10); Consumption = ($Lines -join "`n"); Metrics = ($Met | ConvertTo-Json -Depth 10); Diagnostics = ($Diag -join "`n") }
    }

    function Add-ZipText($Archive, [string]$Name, [string]$Text)
    {
        $E = $Archive.CreateEntry($Name)
        $W = [IO.StreamWriter]::new($E.Open(), [Text.UTF8Encoding]::new($false))
        try { $W.Write($Text) } finally { $W.Dispose() }
    }

    # Writes a per-subscription zip; with -Wrap, a wrapper zip holding it.
    function Write-FakeZip([string]$Path, $Run, [switch]$Wrap)
    {
        $Ms = [IO.MemoryStream]::new()
        $z = [IO.Compression.ZipArchive]::new($Ms, [IO.Compression.ZipArchiveMode]::Create, $true)
        Add-ZipText -Archive $z -Name 'Inventory_ResourcesReport_1.json' -Text $Run.Inventory
        Add-ZipText -Archive $z -Name 'Consumption_ResourcesReport_1.csv' -Text $Run.Consumption
        Add-ZipText -Archive $z -Name 'Metrics_ResourcesReport_1.json' -Text $Run.Metrics
        Add-ZipText -Archive $z -Name 'Diagnostics_ResourcesReport_1.log' -Text $Run.Diagnostics
        $z.Dispose()
        if ($Wrap)
        {
            $Fs = [IO.File]::Create($Path)
            $O = [IO.Compression.ZipArchive]::new($Fs, [IO.Compression.ZipArchiveMode]::Create)
            $E = $O.CreateEntry('ResourcesReport_1.zip'); $S = $E.Open(); $Ms.Position = 0; $Ms.CopyTo($S); $S.Dispose()
            Add-ZipText -Archive $O -Name 'RunSummary.log' -Text 'ok'
            $O.Dispose(); $Fs.Dispose()
        }
        else { [IO.File]::WriteAllBytes($Path, $Ms.ToArray()) }
        return $Path
    }
}

Describe 'Invoke-RdaBeforeAfter helpers' {
    BeforeAll { . $script:Customer }

    It 'finds Azure CLI calls but not comments or messages' {
        $T = Join-Path $TestDrive 'tree1'; New-Item -ItemType Directory (Join-Path $T 'Functions') -Force | Out-Null
        Set-Content (Join-Path $T 'ResourceInventory.ps1') "# az login is old`nWrite-Host 'run az login first'"
        Test-RdaTreeNeedsAzCli -TreePath $T | Should -BeFalse
        Set-Content (Join-Path $T 'Functions/X.ps1') '    $Raw = az account show --output json 2>$null'
        Test-RdaTreeNeedsAzCli -TreePath $T | Should -BeTrue
        Set-Content (Join-Path $T 'Functions/X.ps1') '    $Secret | az login --service-principal'
        Test-RdaTreeNeedsAzCli -TreePath $T | Should -BeTrue
        Set-Content (Join-Path $T 'Functions/X.ps1') '            $Global:Subscriptions = @(az account list --output json | ConvertFrom-Json)'
        Test-RdaTreeNeedsAzCli -TreePath $T | Should -BeTrue
    }

    It 'leaves no script open after it found an Azure CLI call' -Skip:(-not $IsLinux) {
        # Windows refuses to write or remove an open file. Linux allows both, so the open files of this process are read.
        $T = Join-Path $TestDrive 'tree-open'; New-Item -ItemType Directory $T | Out-Null
        $File = Join-Path $T 'ResourceInventory.ps1'
        Set-Content -LiteralPath $File "az account show`nWrite-Host 'more'"
        $Open = { @([IO.Directory]::GetFiles('/proc/self/fd') | ForEach-Object { try { [IO.File]::ResolveLinkTarget($_, $false).FullName } catch { $null = $_ } } | Where-Object { $_ -ceq $File }).Count }
        $Held = [IO.File]::OpenRead($File)
        try { & $Open | Should -Be 1 -Because 'an open file is seen' } finally { $Held.Dispose() }
        Test-RdaTreeNeedsAzCli -TreePath $T | Should -BeTrue
        & $Open | Should -Be 0
    }

    It 'reads the commit id from a zip comment, and empty when there is none' {
        $P = Join-Path $TestDrive 'c.zip'
        $Fs = [IO.File]::Create($P); $z = [IO.Compression.ZipArchive]::new($Fs, [IO.Compression.ZipArchiveMode]::Create); $null = $z.CreateEntry('x'); $z.Dispose(); $Fs.Dispose()
        Get-RdaZipComment -Path $P | Should -Be ''
        # Append a comment by hand: the last 2 bytes of the end record hold its length.
        $Bytes = [IO.File]::ReadAllBytes($P)
        $C = [Text.Encoding]::ASCII.GetBytes('0123456789abcdef0123456789abcdef01234567')
        $Bytes[$Bytes.Length - 2] = $C.Length; $Bytes[$Bytes.Length - 1] = 0
        [IO.File]::WriteAllBytes($P, $Bytes + $C)
        Get-RdaZipComment -Path $P | Should -Be '0123456789abcdef0123456789abcdef01234567'
    }

    It 'counts rows of a report zip, quoted line breaks included' {
        $Run = Get-FakeRun -ConsRows 5
        $Run.Consumption = $Run.Consumption + "`n" + '"{""a"":""line1' + "`n" + 'line2""}","Storage","m9","1","2026-10-01","2026-10-02","/x"'
        $P = Write-FakeZip (Join-Path $TestDrive 'cnt.zip') $Run -Wrap
        $C = Get-RdaZipCount -Path $P
        $C.reports | Should -Be 1
        $C.inventoryRows | Should -Be 4
        $C.inventoryBySection.VirtualMachines | Should -Be 2
        $C.consumptionRows | Should -Be 6
        $C.metricsRows | Should -Be 2
        ($C | ConvertTo-Json -Depth 5) | Should -Not -Match $script:S1
    }

    It 'rejects a bad tenant id before doing anything' {
        $Out = & $script:Pwsh -NoProfile -NonInteractive -File $script:Customer -TenantID 'nope' -SubscriptionID $script:S1 -OutputDirectory (Join-Path $TestDrive 'o1') 2>&1
        $LASTEXITCODE | Should -Be 1
        ($Out -join "`n") | Should -Match 'TenantID'
        Test-Path (Join-Path $TestDrive 'o1') | Should -BeFalse
    }

    It 'refuses an output folder that is not empty' {
        $D = Join-Path $TestDrive 'o2'; New-Item -ItemType Directory $D | Out-Null; Set-Content (Join-Path $D 'x') 'x'
        $Out = & $script:Pwsh -NoProfile -NonInteractive -File $script:Customer -TenantID $script:S1 -SubscriptionID $script:S1 -OutputDirectory $D 2>&1
        $LASTEXITCODE | Should -Be 1
        ($Out -join "`n") | Should -Match 'not empty'
    }

    It 'stops with advice when the After branch is not on GitHub, and deletes the code folder' {
        # GitHub and the Az module check are stand-ins: GitHub answers 404 for the branch, so no network is used.
        Mock Invoke-WebRequest { throw [Microsoft.PowerShell.Commands.HttpResponseException]::new('Response status code does not indicate success: 404 (Not Found).', [System.Net.Http.HttpResponseMessage]::new([System.Net.HttpStatusCode]::NotFound)) }
        Mock Invoke-RdaAzModuleCheck { [pscustomobject]@{ Ok = $true; Modules = @() } }
        Mock Import-Module { } -ParameterFilter { $Name -eq 'Az.Accounts' }
        $D = Join-Path $TestDrive 'o3'
        $Bz = Join-Path $TestDrive 'before-code.zip'
        $T = Join-Path $TestDrive 'bt'; New-Item -ItemType Directory $T | Out-Null; Set-Content (Join-Path $T 'ResourceInventory.ps1') '# stand-in'
        Compress-Archive -Path (Join-Path $T '*') -DestinationPath $Bz
        $Out = @(Invoke-RdaBeforeAfter -TenantID $script:S1 -SubscriptionID $script:S1 -OutputDirectory $D -BeforeCodePath $Bz -AfterBranch 'no-such-branch-for-this-test' 6>&1)
        @($Out | Where-Object { $_ -is [int] }) | Should -Be @(1)
        $Text = @($Out | Where-Object { $_ -isnot [int] } | ForEach-Object { [string]$_ }) -join "`n"
        $Text | Should -Match ([regex]::Escape("Branch 'no-such-branch-for-this-test' was not found on github.com/pmorgenrood/resource-discovery-for-azure."))
        $Text | Should -Match 'Try -AfterBranch all-fixes-2026-11-02'
        Should -Invoke Invoke-WebRequest -Times 1 -Exactly
        Test-Path (Join-Path $D 'code') | Should -BeFalse
    }

    It 'on a th-TH host names the default output folder with the Gregorian date' {
        # th-TH writes dates in the Thai Buddhist calendar (2026 is 2569). DateTime.Year is the Gregorian year.
        # The Az module check is a stand-in that fails, so the run stops once it has named the folder.
        Mock Invoke-RdaAzModuleCheck { [pscustomobject]@{ Ok = $false; Modules = @() } }
        $Here = Join-Path $TestDrive 'thai-default'; New-Item -ItemType Directory $Here | Out-Null
        $Was = [System.Globalization.CultureInfo]::CurrentCulture
        Push-Location -LiteralPath $Here
        try
        {
            [System.Globalization.CultureInfo]::CurrentCulture = [System.Globalization.CultureInfo]::GetCultureInfo('th-TH')
            $Out = @(Invoke-RdaBeforeAfter -TenantID $script:S1 -SubscriptionID $script:S1 -AfterBranch 'main' 6>&1)
        }
        finally { [System.Globalization.CultureInfo]::CurrentCulture = $Was; Pop-Location }
        @($Out | Where-Object { $_ -is [int] }) | Should -Be @(1)
        $Line = @($Out | ForEach-Object { [string]$_ } | Where-Object { $_ -like 'Output folder: *' })
        $Line.Count | Should -Be 1 -Because ($Out -join "`n")
        $Name = Split-Path -Leaf $Line[0].Substring('Output folder: '.Length)
        $Name | Should -Match '^rda-before-after-\d{8}-\d{6}$'
        $Name.Substring('rda-before-after-'.Length, 4) | Should -BeIn @([string][datetime]::UtcNow.Year, [string]([datetime]::UtcNow.Year - 1)) -Because $Name
    }
}

Describe 'Invoke-RdaBeforeAfter report counts, run arguments and result' {
    BeforeAll { . $script:Customer }

    It 'counts metrics rows with MetricError true, and leaves nulls out' {
        $Run = Get-FakeRun -Metrics 3
        $V = '"MetricCount":1,"MetricValue":1.5,"MetricPercentile":2,"MetricSeries":[1]'
        $Run.Metrics = '{"Metrics":[{"ID":"a","MetricError":true,' + $V + '},null,{"ID":"b","MetricError":false,' + $V + '},{"ID":"c","MetricError":"true",' + $V + '}],"Other":{"x":[1,2]}}'
        $C = Get-RdaZipCount -Path (Write-FakeZip (Join-Path $TestDrive 'met.zip') $Run -Wrap)
        $C.metricsRows | Should -Be 3
        $C.metricsErrorRows | Should -Be 1 -Because 'only a JSON true counts, not the text "true"'
        @($C.problems) | Should -Contain 'metrics value or series not a number, or MetricError not true or false'
        @($C.problems) | Should -Contain 'metrics record not an object'
    }

    It 'counts inventory sections without reading other values as rows' {
        $Run = Get-FakeRun
        $Run.Inventory = '{"Version":"3.2.3","VirtualMachines":[{"ID":"a","Tags":[1,2,3]},{"ID":"b"}],"Note":{"VMDisk":[1,2]},"VMDisk":[],"PublicIP":[{"ID":"c"}]}'
        $C = Get-RdaZipCount -Path (Write-FakeZip (Join-Path $TestDrive 'inv.zip') $Run -Wrap)
        $C.inventoryRows | Should -Be 3
        $C.inventoryBySection.VirtualMachines | Should -Be 2
        $C.inventoryBySection.VMDisk | Should -Be 0
        $C.inventoryBySection.PublicIP | Should -Be 1
    }

    It 'notes a cut-off inventory or metrics file and a consumption file with an open quote, and goes on' {
        $Run = Get-FakeRun
        $Run.Inventory = '{"VirtualMachines":[{"ID":"a"},'
        $Run.Metrics = '{"Metrics":[{"ID":"a"'
        $Run.Consumption = "a,b`n1,""x`n2,3"
        $C = Get-RdaZipCount -Path (Write-FakeZip (Join-Path $TestDrive 'bad.zip') $Run -Wrap)
        $C.reports | Should -Be 1
        @($C.problems) | Should -Contain 'inventory file could not be read'
        @($C.problems) | Should -Contain 'a metrics file could not be read'
        @($C.problems) | Should -Contain 'consumption file could not be read'
    }

    It 'gives a fixed problem for a zip that cannot be opened, never a stop' {
        $P = Join-Path $TestDrive 'corrupt.zip'
        [IO.File]::WriteAllBytes($P, [byte[]](0x50, 0x4B, 0x03, 0x04, 1, 2))
        $C = Get-RdaZipCountSafe -Path $P
        $C.reports | Should -Be 0
        @($C.problems) | Should -Be @('report zip could not be read')
    }

    It 'streams every file and leaves no temp file behind' {
        $Body = (Get-Command Get-RdaZipCount).Definition + (Get-Command Measure-RdaInventoryEntry).Definition + (Get-Command Measure-RdaMetricsEntry).Definition + (Get-Command Measure-RdaCsvEntry).Definition
        $Body | Should -Not -Match 'MemoryStream|ReadToEnd|ConvertFrom-Json'
        $Before = @(Get-ChildItem -LiteralPath ([IO.Path]::GetTempPath()) -Filter 'rda-ab-*.zip' -ErrorAction SilentlyContinue).Count
        $null = Get-RdaZipCount -Path (Write-FakeZip (Join-Path $TestDrive 'tmp.zip') (Get-FakeRun) -Wrap)
        @(Get-ChildItem -LiteralPath ([IO.Path]::GetTempPath()) -Filter 'rda-ab-*.zip' -ErrorAction SilentlyContinue).Count | Should -Be $Before
    }

    It 'passes -DeviceLogin to the runs only when asked, each argument on its own' {
        $T = '22222222-2222-2222-2222-222222222222'
        $A = Get-RdaSideArgument -Tree '/x/tree' -ReportDir '/x/r p' -Tenant $T -Subscription $script:S1 -UseDeviceCode
        $A | Should -Contain '-DeviceLogin'
        $A | Should -Contain '/x/r p'
        $A[$A.IndexOf('-TenantID') + 1] | Should -Be $T
        Get-RdaSideArgument -Tree '/x/tree' -ReportDir '/x/r' -Tenant $T -Subscription $script:S1 -Mask | Should -Not -Contain '-DeviceLogin'
        Get-RdaSideArgument -Tree '/x/tree' -ReportDir '/x/r' -Tenant $T -Subscription $script:S1 -Mask | Should -Contain '-Obfuscate'
    }

    It 'counts a run that wrote its report with exit 3, 4 or 5 as compared, and not one with no zip' {
        Test-RdaRunsComparable -Sides @(@{ exitCode = 0; zip = 'a'; counts = @{ reports = 1; problems = @() } }, @{ exitCode = 3; zip = 'b'; counts = @{ reports = 1; problems = @() } }) | Should -BeTrue
        Test-RdaRunsComparable -Sides @(@{ exitCode = 0; zip = 'a'; counts = @{ reports = 1; problems = @() } }, @{ exitCode = 5; zip = 'b'; counts = @{ reports = 1; problems = @() } }) | Should -BeTrue
        Test-RdaRunsComparable -Sides @(@{ exitCode = 0; zip = 'a'; counts = @{ reports = 1; problems = @() } }, @{ exitCode = 2; zip = $null }) | Should -BeFalse
        Test-RdaRunsComparable -Sides @(@{ exitCode = 1; zip = 'a'; counts = @{ reports = 1; problems = @() } }, @{ exitCode = 0; zip = 'b'; counts = @{ reports = 1; problems = @() } }) | Should -BeFalse
    }

    It 'does not count a zip that could not be read, or one with no inventory file' {
        $Ok = @{ exitCode = 0; zip = 'a'; counts = @{ reports = 1; problems = @() } }
        Test-RdaRunsComparable -Sides @($Ok, @{ exitCode = 0; zip = 'b'; counts = @{ reports = 1; problems = @() } }) | Should -BeTrue
        Test-RdaRunsComparable -Sides @($Ok, @{ exitCode = 0; zip = 'b'; counts = (Get-RdaZipCountSafe -Path (Join-Path $TestDrive 'none.zip')) }) | Should -BeFalse
        Test-RdaRunsComparable -Sides @($Ok, @{ exitCode = 0; zip = 'b'; counts = @{ reports = 1; problems = @('no inventory file') } }) | Should -BeFalse
    }

    It 'does not count a report with a file that could not be read' {
        $Run = Get-FakeRun
        $Run.Consumption = "a,b`n1,""x`n2,3"
        $C = Get-RdaZipCount -Path (Write-FakeZip (Join-Path $TestDrive 'badcsv.zip') $Run -Wrap)
        @($C.problems) | Should -Contain 'consumption file could not be read'
        $Ok = @{ exitCode = 0; zip = 'a'; counts = @{ reports = 1; problems = @() } }
        Test-RdaRunsComparable -Sides @($Ok, @{ exitCode = 0; zip = 'b'; counts = $C }) | Should -BeFalse
    }

    It 'notes files the reader would drop or refuse: <Case>' -TestCases @(
        @{ Case = 'metrics with no Metrics list'; Set = { param($R) $R.Metrics = '{"Wrong":[]}' }; Want = 'metrics file has no Metrics list' }
        @{ Case = 'metrics value null'; Set = { param($R) $R.Metrics = '{"Metrics":[{"ID":"a","MetricCount":null,"MetricValue":1,"MetricPercentile":1,"MetricError":false,"MetricSeries":[1]}]}' }; Want = 'metrics value or series not a number, or MetricError not true or false' }
        @{ Case = 'MetricError as text'; Set = { param($R) $R.Metrics = '{"Metrics":[{"ID":"a","MetricCount":1,"MetricValue":1,"MetricPercentile":1,"MetricError":"false","MetricSeries":[1]}]}' }; Want = 'metrics value or series not a number, or MetricError not true or false' }
        @{ Case = 'MetricSeries null'; Set = { param($R) $R.Metrics = '{"Metrics":[{"ID":"a","MetricCount":1,"MetricValue":1,"MetricPercentile":1,"MetricError":false,"MetricSeries":null}]}' }; Want = 'metrics value or series not a number, or MetricError not true or false' }
        @{ Case = 'MetricSeries missing'; Set = { param($R) $R.Metrics = '{"Metrics":[{"ID":"a","MetricCount":1,"MetricValue":1,"MetricPercentile":1,"MetricError":false}]}' }; Want = 'metrics value or series not a number, or MetricError not true or false' }
        @{ Case = 'MetricSeries text'; Set = { param($R) $R.Metrics = '{"Metrics":[{"ID":"a","MetricCount":1,"MetricValue":1,"MetricPercentile":1,"MetricError":false,"MetricSeries":"3"}]}' }; Want = 'metrics value or series not a number, or MetricError not true or false' }
        @{ Case = 'MetricSeries list with null'; Set = { param($R) $R.Metrics = '{"Metrics":[{"ID":"a","MetricCount":1,"MetricValue":1,"MetricPercentile":1,"MetricError":false,"MetricSeries":[1,null]}]}' }; Want = 'metrics value or series not a number, or MetricError not true or false' }
        @{ Case = 'a null entry in the Metrics list'; Set = { param($R) $R.Metrics = '{"Metrics":[null]}' }; Want = 'metrics record not an object' }
        @{ Case = 'a scalar entry in the Metrics list'; Set = { param($R) $R.Metrics = '{"Metrics":[42]}' }; Want = 'metrics record not an object' }
        @{ Case = 'inventory record not an object'; Set = { param($R) $R.Inventory = '{"VirtualMachines":[42,{"ID":"a","Name":"b"}]}' }; Want = 'inventory record not an object' }
        @{ Case = 'consumption with a renamed header'; Set = { param($R) $R.Consumption = "WrongHeader`n1" }; Want = 'consumption header missing' }
        @{ Case = 'consumption Quantity with a comma'; Set = { param($R) $R.Consumption = "ResourceId,MeterCategory,MeterSubCategory,MeterName,MeterId,Quantity,UsageStartTime,UsageEndTime`n/x,a,b,c,m,""1,5"",2026-10-01T00:00:00Z,2026-10-02T00:00:00Z" }; Want = 'consumption number or date that does not parse' }
        @{ Case = 'consumption missing Quantity header'; Set = { param($R) $R.Consumption = "ResourceId,MeterCategory,MeterSubCategory,MeterName,MeterId,UsageStartTime,UsageEndTime`n/x,a,b,c,m,2026-10-01T00:00:00Z,2026-10-02T00:00:00Z" }; Want = 'consumption header missing' }
        @{ Case = 'consumption short row'; Set = { param($R) $R.Consumption = "ResourceId,MeterCategory,MeterSubCategory,MeterName,MeterId,Quantity,UsageStartTime,UsageEndTime`nm" }; Want = 'consumption number or date that does not parse' }
        @{ Case = 'inventory ID as a number'; Set = { param($R) $R.Inventory = '{"VirtualMachines":[{"ID":5,"Name":"a"}]}' }; Want = 'inventory ID, Name or SKU not a string' }
        @{ Case = 'inventory section as an object'; Set = { param($R) $R.Inventory = '{"VirtualMachines":{"ID":"a"}}' }; Want = 'inventory section not a list' }
    ) {
        param($Case, $Set, $Want)
        $null = $Case
        $Run = Get-FakeRun
        & $Set $Run
        $C = Get-RdaZipCount -Path (Write-FakeZip (Join-Path $TestDrive ('c-' + [guid]::NewGuid() + '.zip')) $Run -Wrap)
        @($C.problems) | Should -Contain $Want
        Test-RdaRunsComparable -Sides @(@{ exitCode = 0; zip = 'a'; counts = $C }, @{ exitCode = 0; zip = 'b'; counts = $C }) | Should -BeFalse
    }

    It 'lets a failed-call record (MetricError true) keep a null series, as both releases write it' {
        $Run = Get-FakeRun
        $Run.Metrics = '{"Metrics":[{"ID":"a","MetricCount":0,"MetricValue":0,"MetricPercentile":0,"MetricError":true,"MetricSeries":null}]}'
        $C = Get-RdaZipCount -Path (Write-FakeZip (Join-Path $TestDrive 'errnull.zip') $Run -Wrap)
        @($C.problems).Count | Should -Be 0
        $C.metricsErrorRows | Should -Be 1
    }

    It 'counts rows the reader drops one by one, without calling the file bad' {
        $Run = Get-FakeRun
        $Run.Consumption = "ResourceId,MeterCategory,MeterSubCategory,MeterName,MeterId,Quantity,UsageStartTime,UsageEndTime`n,a,b,c,m,1,2026-10-01T00:00:00Z,2026-10-02T00:00:00Z`n/x,a,b,c,,1,2026-10-01T00:00:00Z,2026-10-02T00:00:00Z`n/x,a,b,c,m,-2,2026-10-01T00:00:00Z,2026-10-02T00:00:00Z`n/x,a,b,c,m,2.5,10/01/2026 00:00:00,10/02/2026 00:00:00"
        $C = Get-RdaZipCount -Path (Write-FakeZip (Join-Path $TestDrive 'drop.zip') $Run -Wrap)
        $C.consumptionRows | Should -Be 4
        $C.consumptionDroppedRows | Should -Be 3
        @($C.problems).Count | Should -Be 0
    }

    It 'notes a report with no consumption file, no metrics file, or an empty consumption file' {
        $Run = Get-FakeRun
        $P = Join-Path $TestDrive 'inv-only.zip'
        $Fs = [IO.File]::Create($P); $Z = [IO.Compression.ZipArchive]::new($Fs, [IO.Compression.ZipArchiveMode]::Create)
        Add-ZipText -Archive $Z -Name 'Inventory_1.json' -Text $Run.Inventory
        $Z.Dispose(); $Fs.Dispose()
        $C = Get-RdaZipCount -Path $P
        @($C.problems) | Should -Contain 'no consumption file'
        @($C.problems) | Should -Contain 'no metrics file'
        Test-RdaRunsComparable -Sides @(@{ exitCode = 0; zip = 'a'; counts = $C }, @{ exitCode = 0; zip = 'b'; counts = $C }) | Should -BeFalse
        $Run.Consumption = ''
        $C = Get-RdaZipCount -Path (Write-FakeZip (Join-Path $TestDrive 'empty-csv.zip') $Run -Wrap)
        @($C.problems) | Should -Contain 'consumption header missing'
    }

    It 'takes only an inventory file whose name starts with Inventory' {
        $Run = Get-FakeRun
        $P = Join-Path $TestDrive 'name.zip'
        $Fs = [IO.File]::Create($P); $Z = [IO.Compression.ZipArchive]::new($Fs, [IO.Compression.ZipArchiveMode]::Create)
        Add-ZipText -Archive $Z -Name 'Full_Inventory_1.json' -Text $Run.Inventory
        Add-ZipText -Archive $Z -Name 'Consumption_1.csv' -Text $Run.Consumption
        $Z.Dispose(); $Fs.Dispose()
        @((Get-RdaZipCount -Path $P).problems) | Should -Contain 'no inventory file'
    }

    It 'gives every count key for a zip that could not be read' {
        $C = Get-RdaZipCountSafe -Path (Join-Path $TestDrive 'missing.zip')
        foreach ($K in 'reports', 'inventoryRows', 'inventoryBySection', 'consumptionRows', 'consumptionDroppedRows', 'metricsRows', 'metricsErrorRows', 'problems') { $C.Contains($K) | Should -BeTrue -Because $K }
    }
}
