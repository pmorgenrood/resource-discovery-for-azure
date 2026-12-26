# Merge-RecoveryData unit tests
# =============================================================================
# Offline, self-contained tests for the recovery-merge splice + re-package
# helper in Functions/RecoveryMerge.Functions.ps1. Each test builds a synthetic
# "gap" bundle (the incomplete run) and a "recovery" bundle (the scoped re-run)
# in a temp dir - Inventory_*.json plus optional Consumption_*.csv,
# Metrics_*.json and ObfuscationDictionary_*.json - then calls Merge-RecoveryData
# and asserts the splice, the packaging, and the fail-loud guards.
#
# No live Azure and no external fixture zip: the function only reads/writes files
# and re-invokes Extension/Summary.ps1 to regenerate the HTML, so a temp bundle
# is enough to drive it end to end. The only literal GUID used in synthetic ARM
# paths is the Azure docs placeholder (12345678-...-123456789012); obfuscation
# tokens are minted at runtime. No customer data.
# =============================================================================

BeforeAll {
    $script:FnFile = Join-Path (Split-Path $PSScriptRoot -Parent) 'Functions/RecoveryMerge.Functions.ps1'
    if (-not (Test-Path -Path $script:FnFile))
    {
        throw "RecoveryMerge.Functions.ps1 not found at $script:FnFile"
    }
    . $script:FnFile
    if (-not (Get-Command -Name 'Merge-RecoveryData' -ErrorAction SilentlyContinue))
    {
        throw 'Merge-RecoveryData was not defined after dot-sourcing RecoveryMerge.Functions.ps1'
    }

    $script:TmpRoot = Join-Path ([System.IO.Path]::GetTempPath()) ('RecoveryMergeTest_' + [guid]::NewGuid().ToString())
    New-Item -ItemType Directory -Path $script:TmpRoot -Force | Out-Null

    # Canonical empty-consumption header the function writes when no CSV exists.
    $script:CsvHeader = 'InstanceData,MeterCategory,MeterId,MeterName,MeterRegion,MeterSubCategory,Quantity,Unit,UsageStartTime,UsageEndTime,ResourceId,ResourceLocation,ConsumptionMeter,ReservationId,ReservationOrderId,Tags,DeploymentSku'
    $script:DocsGuid = '12345678-1234-1234-1234-123456789012'

    # Fresh, isolated gap/recovery/output folders per test case.
    function New-Case
    {
        $Id = [guid]::NewGuid().ToString('N').Substring(0, 8)
        [pscustomobject]@{
            Gap      = Join-Path $script:TmpRoot ("gap_$Id")
            Recovery = Join-Path $script:TmpRoot ("rec_$Id")
            Output   = Join-Path $script:TmpRoot ("out_$Id")
        }
    }

    # One synthetic resource record with the common fields Summary.ps1 samples.
    function New-Record([string]$Name, [string]$Rg = 'rg-app')
    {
        [ordered]@{
            Name          = $Name
            Subscription  = 'prod_sub'
            Location      = 'eastus'
            ResourceGroup = $Rg
            ID            = ('/subscriptions/{0}/resourceGroups/{1}/providers/Microsoft.Compute/virtualMachines/{2}' -f $script:DocsGuid, $Rg, $Name)
        }
    }

    # The record a masked run writes: a token for the name, the group and the subscription, and in
    # the id (one flat token for the whole id, as an older version wrote it, or a masked path).
    function New-MaskedRecord([string]$Token, [switch]$MaskedPath)
    {
        $Record = New-Record $Token -Rg $Token
        $Record.Subscription = $Token
        $Record.ID = $(if ($MaskedPath) { '/subscriptions/{0}/resourcegroups/{0}/providers/microsoft.compute/virtualmachines/{0}' -f $Token } else { $Token })
        $Record
    }

    # Write a bundle folder. Inventory is a hashtable of service-name -> record[].
    function New-Bundle
    {
        param(
            [Parameter(Mandatory)][string]$Dir,
            [Parameter(Mandatory)][string]$Base,
            $Inventory,
            [string]$ConsumptionCsv,
            [hashtable]$MetricsFiles,
            $Dictionary
        )
        New-Item -ItemType Directory -Path $Dir -Force | Out-Null
        if ($null -ne $Inventory)
        {
            ($Inventory | ConvertTo-Json -Depth 100) | Out-File -FilePath (Join-Path $Dir ('Inventory_{0}.json' -f $Base)) -Encoding utf8
        }
        if ($PSBoundParameters.ContainsKey('ConsumptionCsv') -and $null -ne $ConsumptionCsv)
        {
            $ConsumptionCsv | Out-File -FilePath (Join-Path $Dir ('Consumption_{0}.csv' -f $Base)) -Encoding utf8
        }
        if ($null -ne $MetricsFiles)
        {
            foreach ($Suffix in $MetricsFiles.Keys)
            {
                $MetricsFiles[$Suffix] | Out-File -FilePath (Join-Path $Dir ('Metrics_{0}{1}.json' -f $Base, $Suffix)) -Encoding utf8
            }
        }
        if ($null -ne $Dictionary)
        {
            ($Dictionary | ConvertTo-Json -Depth 10) | Out-File -FilePath (Join-Path $Dir ('ObfuscationDictionary_{0}.json' -f $Base)) -Encoding utf8
        }
    }

    # Expand a produced zip and return the entry file names.
    function Get-ZipEntryNames([string]$ZipPath)
    {
        $Dest = Join-Path $script:TmpRoot ('unzip_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
        Expand-Archive -Path $ZipPath -DestinationPath $Dest -Force
        @(Get-ChildItem -Path $Dest -File | Select-Object -ExpandProperty Name)
    }

    $script:GapBase = 'GapReport_20260101_000000'
    $script:RecBase = 'RecReport_20260102_000000'
}

AfterAll {
    if ($script:TmpRoot -and (Test-Path -Path $script:TmpRoot))
    {
        Remove-Item -Path $script:TmpRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Describe 'Merge-RecoveryData inventory splice' {

    It 'adds a missing service key from the recovery bundle (default = all keys)' {
        $C = New-Case
        New-Bundle -Dir $C.Gap -Base $script:GapBase -Inventory ([ordered]@{
                Version         = '3.2.3'
                VirtualMachines = @((New-Record 'vm01'))
            })
        New-Bundle -Dir $C.Recovery -Base $script:RecBase -Inventory ([ordered]@{
                Version     = '3.2.3'
                AppServices = @((New-Record 'app01'))
            })

        $Result = Merge-RecoveryData -GapBundlePath $C.Gap -RecoveryBundlePath $C.Recovery -OutputPath $C.Output

        $Merged = Get-Content -Path $Result.OutputInventory -Raw | ConvertFrom-Json
        $Merged.PSObject.Properties.Name | Should -Contain 'VirtualMachines' -Because 'the gap inventory key must be preserved'
        $Merged.PSObject.Properties.Name | Should -Contain 'AppServices' -Because 'the recovered key must be spliced in'
        @($Merged.AppServices).Count | Should -Be 1
    }

    It 'replaces an existing service key when the recovery bundle provides the same key' {
        $C = New-Case
        New-Bundle -Dir $C.Gap -Base $script:GapBase -Inventory ([ordered]@{
                Version         = '3.2.3'
                VirtualMachines = @((New-Record 'vm-old'))
            })
        New-Bundle -Dir $C.Recovery -Base $script:RecBase -Inventory ([ordered]@{
                Version         = '3.2.3'
                VirtualMachines = @((New-Record 'vm-new-a'), (New-Record 'vm-new-b'))
            })

        $Result = Merge-RecoveryData -GapBundlePath $C.Gap -RecoveryBundlePath $C.Recovery -OutputPath $C.Output

        $Merged = Get-Content -Path $Result.OutputInventory -Raw | ConvertFrom-Json
        @($Merged.VirtualMachines).Count | Should -Be 2 -Because 'the recovery key replaces the gap key, not appends to it'
        @($Merged.VirtualMachines.Name) | Should -Not -Contain 'vm-old'
    }

    It 'splices a FabricCapacities section with its nested Airflow jobs unchanged' {
        $C = New-Case
        $Fabric = (New-Record 'capdata01')
        $Fabric['SKU'] = 'F64'
        $Fabric['ActiveHours'] = 696
        $Fabric['AirflowStatus'] = 'Collected'
        $Fabric['AirflowJobs'] = @([ordered]@{ NodeSize = 'Small'; ShutdownPolicy = 'OneHourInactivity'; MinNodeCount = 5; MaxNodeCount = 7 })
        New-Bundle -Dir $C.Gap -Base $script:GapBase -Inventory ([ordered]@{ Version = '3.2.3'; VirtualMachines = @((New-Record 'vm01')) })
        New-Bundle -Dir $C.Recovery -Base $script:RecBase -Inventory ([ordered]@{ Version = '3.2.3'; FabricCapacities = @($Fabric) })

        $Result = Merge-RecoveryData -GapBundlePath $C.Gap -RecoveryBundlePath $C.Recovery -OutputPath $C.Output

        $Merged = Get-Content -Path $Result.OutputInventory -Raw | ConvertFrom-Json
        @($Merged.FabricCapacities).Count | Should -Be 1
        $Merged.FabricCapacities[0].AirflowJobs[0].ShutdownPolicy | Should -Be 'OneHourInactivity'
        $Merged.FabricCapacities[0].AirflowJobs[0].MaxNodeCount | Should -Be 7
        $Merged.FabricCapacities[0].ActiveHours | Should -Be 696
        @($Merged.VirtualMachines).Count | Should -Be 1
    }

    It 'returns MergedServiceKeys listing exactly what was spliced' {
        $C = New-Case
        New-Bundle -Dir $C.Gap -Base $script:GapBase -Inventory ([ordered]@{ Version = '3.2.3'; VirtualMachines = @((New-Record 'vm01')) })
        New-Bundle -Dir $C.Recovery -Base $script:RecBase -Inventory ([ordered]@{ Version = '3.2.3'; AppServices = @((New-Record 'app01')); StorageAcc = @((New-Record 'sa01')) })

        $Result = Merge-RecoveryData -GapBundlePath $C.Gap -RecoveryBundlePath $C.Recovery -OutputPath $C.Output

        @($Result.MergedServiceKeys) | Should -Contain 'AppServices'
        @($Result.MergedServiceKeys) | Should -Contain 'StorageAcc'
        @($Result.MergedServiceKeys) | Should -Not -Contain 'Version' -Because 'the Version marker is not a service key'
    }

    It 'names inventory, html and zip outputs from the gap bundle base' {
        $C = New-Case
        New-Bundle -Dir $C.Gap -Base $script:GapBase -Inventory ([ordered]@{ Version = '3.2.3'; VirtualMachines = @((New-Record 'vm01')) })
        New-Bundle -Dir $C.Recovery -Base $script:RecBase -Inventory ([ordered]@{ Version = '3.2.3'; AppServices = @((New-Record 'app01')) })

        $Result = Merge-RecoveryData -GapBundlePath $C.Gap -RecoveryBundlePath $C.Recovery -OutputPath $C.Output

        $Result.BundleBase | Should -Be $script:GapBase
        (Split-Path $Result.OutputInventory -Leaf) | Should -Be ('Inventory_{0}.json' -f $script:GapBase)
        (Split-Path $Result.OutputHtml -Leaf) | Should -Be ('{0}.html' -f $script:GapBase)
        Test-Path -Path $Result.OutputZip | Should -BeTrue
        Test-Path -Path $Result.OutputHtml | Should -BeTrue
    }

    It 'merges bundles in folders with [ or ] in their names and writes only to the output folder (<Label>)' -ForEach @(
        @{ Label = 'gap consumption and metrics'; Recover = $false },
        @{ Label = '-RecoverConsumption -RecoverMetrics'; Recover = $true }
    ) {
        $Plain = New-Case
        $Csv = "$script:CsvHeader`n{},Compute,m1,A-METER,eastus,vm,1,Hours,2026-01-01,2026-01-02,/id,eastus,,,"
        New-Bundle -Dir $Plain.Gap -Base $script:GapBase -Inventory ([ordered]@{ Version = '3.2.3'; VirtualMachines = @((New-Record 'vm01')) }) -ConsumptionCsv $Csv -MetricsFiles @{ '__0' = '{"Metrics":["gap-metric"]}' }
        New-Bundle -Dir $Plain.Recovery -Base $script:RecBase -Inventory ([ordered]@{ Version = '3.2.3'; AppServices = @((New-Record 'app01')) }) -ConsumptionCsv $Csv -MetricsFiles @{ '__0' = '{"Metrics":["rec-metric"]}' }
        # Read as a wildcard pattern, 'gap[1]_x' is 'gap1_x' and 'out[1]_x' is 'out1_x': that
        # folder is made here, and nothing may be written to it.
        $Id = [guid]::NewGuid().ToString('N').Substring(0, 8)
        $Gap = Join-Path $script:TmpRoot ('gap[1]_' + $Id)
        $Rec = Join-Path $script:TmpRoot ('rec[ab]_' + $Id)
        $Out = Join-Path $script:TmpRoot ('out[1]_' + $Id)
        $Decoy = Join-Path $script:TmpRoot ('out1_' + $Id)
        [System.IO.Directory]::Move($Plain.Gap, $Gap)
        [System.IO.Directory]::Move($Plain.Recovery, $Rec)
        [void][System.IO.Directory]::CreateDirectory($Decoy)

        $Result = Merge-RecoveryData -GapBundlePath $Gap -RecoveryBundlePath $Rec -OutputPath $Out -RecoverConsumption:$Recover -RecoverMetrics:$Recover -WarningAction SilentlyContinue

        $Result.OutputZip | Should -Be (Join-Path $Out ('{0}.zip' -f $script:GapBase))
        Add-Type -AssemblyName System.IO.Compression.FileSystem
        $Zip = [System.IO.Compression.ZipFile]::OpenRead($Result.OutputZip)
        try { $Names = @($Zip.Entries | ForEach-Object { $_.FullName }) } finally { $Zip.Dispose() }
        $Names | Should -Contain ('Inventory_{0}.json' -f $script:GapBase)
        $Names | Should -Contain ('{0}.html' -f $script:GapBase)
        $Names | Should -Contain ('Consumption_{0}.csv' -f $script:GapBase)
        $Names | Should -Contain ('Metrics_{0}__0.json' -f $script:GapBase)
        $Merged = [System.IO.File]::ReadAllText($Result.OutputInventory) | ConvertFrom-Json
        $Merged.PSObject.Properties.Name | Should -Contain 'VirtualMachines'
        $Merged.PSObject.Properties.Name | Should -Contain 'AppServices'
        $Source = if ($Recover) { 'recovery' } else { 'gap' }
        $Result.ConsumptionSource | Should -Be $Source
        $Result.MetricsSource | Should -Be $Source
        [System.IO.File]::ReadAllText((Join-Path $Out ('Metrics_{0}__0.json' -f $script:GapBase))) | Should -Match ('{0}-metric' -f $(if ($Recover) { 'rec' } else { 'gap' }))
        @([System.IO.Directory]::GetFileSystemEntries($Decoy)).Count | Should -Be 0
    }
}

Describe 'Merge-RecoveryData -Service selection and fail-loud guards' {

    It 'splices only the named service when -Service is an explicit subset' {
        $C = New-Case
        New-Bundle -Dir $C.Gap -Base $script:GapBase -Inventory ([ordered]@{ Version = '3.2.3'; VirtualMachines = @((New-Record 'vm01')) })
        New-Bundle -Dir $C.Recovery -Base $script:RecBase -Inventory ([ordered]@{ Version = '3.2.3'; AppServices = @((New-Record 'app01')); StorageAcc = @((New-Record 'sa01')) })

        $Result = Merge-RecoveryData -GapBundlePath $C.Gap -RecoveryBundlePath $C.Recovery -OutputPath $C.Output -Service 'AppServices'

        @($Result.MergedServiceKeys) | Should -Be @('AppServices')
        $Merged = Get-Content -Path $Result.OutputInventory -Raw | ConvertFrom-Json
        $Merged.PSObject.Properties.Name | Should -Contain 'AppServices'
        $Merged.PSObject.Properties.Name | Should -Not -Contain 'StorageAcc' -Because 'a service not named in -Service must not be spliced'
    }

    It 'takes AVDUsers with -Service AVD, as -Service AVD collects both' {
        $C = New-Case
        New-Bundle -Dir $C.Gap -Base $script:GapBase -Inventory ([ordered]@{ Version = '3.2.3'; VirtualMachines = @((New-Record 'vm01')); AVD = @() })
        New-Bundle -Dir $C.Recovery -Base $script:RecBase -Inventory ([ordered]@{
                Version  = '3.2.3'
                AVD      = @((New-Record 'hp01'))
                AVDUsers = @([ordered]@{ ID = '/subscriptions/12345678-1234-1234-1234-123456789012/resourcegroups/rg-app/providers/microsoft.desktopvirtualization/hostpools/hp01'; Name = 'hp01'; Level = 'HostPool'; MonthlyUsers = 7; PeakConcurrentSessions = 4; ConnectionCount = 52 })
            })

        $Result = Merge-RecoveryData -GapBundlePath $C.Gap -RecoveryBundlePath $C.Recovery -OutputPath $C.Output -Service 'AVD'

        @($Result.MergedServiceKeys) | Should -Be @('AVD', 'AVDUsers')
        $Merged = Get-Content -Path $Result.OutputInventory -Raw | ConvertFrom-Json
        @($Merged.AVDUsers).Count | Should -Be 1
        $Merged.AVDUsers[0].MonthlyUsers | Should -Be 7
        @($Merged.AVD).Count | Should -Be 1
        @($Merged.VirtualMachines).Count | Should -Be 1
    }

    It 'merges -Service AVD of a recovery run that holds no AVDUsers key, as before' {
        $C = New-Case
        New-Bundle -Dir $C.Gap -Base $script:GapBase -Inventory ([ordered]@{ Version = '3.2.3'; VirtualMachines = @((New-Record 'vm01')) })
        New-Bundle -Dir $C.Recovery -Base $script:RecBase -Inventory ([ordered]@{ Version = '3.2.3'; AVD = @((New-Record 'hp01')) })

        $Result = Merge-RecoveryData -GapBundlePath $C.Gap -RecoveryBundlePath $C.Recovery -OutputPath $C.Output -Service 'AVD'

        @($Result.MergedServiceKeys) | Should -Be @('AVD')
    }

    It 'throws when a named -Service is absent from the recovery inventory (partial miss)' {
        $C = New-Case
        New-Bundle -Dir $C.Gap -Base $script:GapBase -Inventory ([ordered]@{ Version = '3.2.3'; VirtualMachines = @((New-Record 'vm01')) })
        New-Bundle -Dir $C.Recovery -Base $script:RecBase -Inventory ([ordered]@{ Version = '3.2.3'; AppServices = @((New-Record 'app01')) })

        { Merge-RecoveryData -GapBundlePath $C.Gap -RecoveryBundlePath $C.Recovery -OutputPath $C.Output -Service 'AppServices', 'Missing' } |
            Should -Throw -ExpectedMessage '*not found in the recovery inventory*'
    }

    It 'throws when the recovery inventory has no service keys and no recover switch is set' {
        $C = New-Case
        New-Bundle -Dir $C.Gap -Base $script:GapBase -Inventory ([ordered]@{ Version = '3.2.3'; VirtualMachines = @((New-Record 'vm01')) })
        New-Bundle -Dir $C.Recovery -Base $script:RecBase -Inventory ([ordered]@{ Version = '3.2.3' })

        { Merge-RecoveryData -GapBundlePath $C.Gap -RecoveryBundlePath $C.Recovery -OutputPath $C.Output } |
            Should -Throw -ExpectedMessage '*nothing to merge*'
    }
}

Describe 'Merge-RecoveryData consumption handling' {

    It 'carries the gap consumption CSV forward by default (ConsumptionSource = gap)' {
        $C = New-Case
        $GapCsv = "$script:CsvHeader`n{},Compute,m1,GAP-METER,eastus,vm,1,Hours,2026-01-01,2026-01-02,/id,eastus,,,"
        New-Bundle -Dir $C.Gap -Base $script:GapBase -Inventory ([ordered]@{ Version = '3.2.3'; VirtualMachines = @((New-Record 'vm01')) }) -ConsumptionCsv $GapCsv
        New-Bundle -Dir $C.Recovery -Base $script:RecBase -Inventory ([ordered]@{ Version = '3.2.3'; AppServices = @((New-Record 'app01')) })

        $Result = Merge-RecoveryData -GapBundlePath $C.Gap -RecoveryBundlePath $C.Recovery -OutputPath $C.Output

        $Result.ConsumptionSource | Should -Be 'gap'
        $OutCsv = Join-Path $C.Output ('Consumption_{0}.csv' -f $script:GapBase)
        (Get-Content -Path $OutCsv -Raw) | Should -Match 'GAP-METER'
    }

    It 'replaces consumption with the recovery CSV under -RecoverConsumption (ConsumptionSource = recovery)' {
        $C = New-Case
        $GapCsv = "$script:CsvHeader`n{},Compute,m1,GAP-METER,eastus,vm,1,Hours,2026-01-01,2026-01-02,/id,eastus,,,"
        $RecCsv = "$script:CsvHeader`n{},Compute,m1,REC-METER,eastus,vm,9,Hours,2026-01-01,2026-01-02,/id,eastus,,,"
        New-Bundle -Dir $C.Gap -Base $script:GapBase -Inventory ([ordered]@{ Version = '3.2.3'; VirtualMachines = @((New-Record 'vm01')) }) -ConsumptionCsv $GapCsv
        New-Bundle -Dir $C.Recovery -Base $script:RecBase -Inventory ([ordered]@{ Version = '3.2.3'; VirtualMachines = @((New-Record 'vm01')) }) -ConsumptionCsv $RecCsv

        $Result = Merge-RecoveryData -GapBundlePath $C.Gap -RecoveryBundlePath $C.Recovery -OutputPath $C.Output -RecoverConsumption

        $Result.ConsumptionSource | Should -Be 'recovery'
        $OutCsv = Join-Path $C.Output ('Consumption_{0}.csv' -f $script:GapBase)
        (Get-Content -Path $OutCsv -Raw) | Should -Match 'REC-METER'
        (Get-Content -Path $OutCsv -Raw) | Should -Not -Match 'GAP-METER'
    }

    It 'throws when -RecoverConsumption is set but the recovery bundle has no CSV' {
        $C = New-Case
        New-Bundle -Dir $C.Gap -Base $script:GapBase -Inventory ([ordered]@{ Version = '3.2.3'; VirtualMachines = @((New-Record 'vm01')) })
        New-Bundle -Dir $C.Recovery -Base $script:RecBase -Inventory ([ordered]@{ Version = '3.2.3'; VirtualMachines = @((New-Record 'vm01')) })

        { Merge-RecoveryData -GapBundlePath $C.Gap -RecoveryBundlePath $C.Recovery -OutputPath $C.Output -RecoverConsumption } |
            Should -Throw -ExpectedMessage '*has no Consumption_*'
        Test-Path -LiteralPath $C.Output | Should -BeFalse -Because 'nothing is written before the stop'
    }

    It 'refuses an -OutputPath that is the <Which> folder, before writing anything' -ForEach @(@{ Which = 'gap' }, @{ Which = 'recovery' }) {
        $C = New-Case
        New-Bundle -Dir $C.Gap -Base $script:GapBase -Inventory ([ordered]@{ Version = '3.2.3'; VirtualMachines = @((New-Record 'vm01')) }) -ConsumptionCsv $script:CsvHeader
        New-Bundle -Dir $C.Recovery -Base $script:RecBase -Inventory ([ordered]@{ Version = '3.2.3'; AppServices = @((New-Record 'app01')) })
        $Out = if ($Which -eq 'gap') { $C.Gap } else { $C.Recovery + [System.IO.Path]::DirectorySeparatorChar }
        $Before = @(Get-ChildItem -LiteralPath $C.Gap, $C.Recovery -File | ForEach-Object { (Get-FileHash -LiteralPath $_.FullName).Hash + ' ' + $_.Name })
        { Merge-RecoveryData -GapBundlePath $C.Gap -RecoveryBundlePath $C.Recovery -OutputPath $Out } | Should -Throw -ExpectedMessage '*is a source bundle folder*Nothing was written*'
        @(Get-ChildItem -LiteralPath $C.Gap, $C.Recovery -File | ForEach-Object { (Get-FileHash -LiteralPath $_.FullName).Hash + ' ' + $_.Name }) | Should -Be $Before
    }

    It 'refuses a relative -OutputPath that names the gap folder from the PowerShell location' {
        # A relative path is read against the PowerShell location, which can
        # differ from the process directory after Set-Location.
        $C = New-Case
        New-Bundle -Dir $C.Gap -Base $script:GapBase -Inventory ([ordered]@{ Version = '3.2.3'; VirtualMachines = @((New-Record 'vm01')) }) -ConsumptionCsv $script:CsvHeader
        New-Bundle -Dir $C.Recovery -Base $script:RecBase -Inventory ([ordered]@{ Version = '3.2.3'; AppServices = @((New-Record 'app01')) })
        $Before = @(Get-ChildItem -LiteralPath $C.Gap -File | ForEach-Object { (Get-FileHash -LiteralPath $_.FullName).Hash + ' ' + $_.Name })
        $ProcessDir = [System.Environment]::CurrentDirectory
        Push-Location -LiteralPath (Split-Path -Parent $C.Gap)
        try
        {
            [System.Environment]::CurrentDirectory = [System.IO.Path]::GetTempPath()
            $Relative = '.' + [System.IO.Path]::DirectorySeparatorChar + (Split-Path -Leaf $C.Gap)
            { Merge-RecoveryData -GapBundlePath $C.Gap -RecoveryBundlePath $C.Recovery -OutputPath $Relative } | Should -Throw -ExpectedMessage '*is a source bundle folder*Nothing was written*'
        }
        finally
        {
            Pop-Location
            [System.Environment]::CurrentDirectory = $ProcessDir
        }
        @(Get-ChildItem -LiteralPath $C.Gap -File | ForEach-Object { (Get-FileHash -LiteralPath $_.FullName).Hash + ' ' + $_.Name }) | Should -Be $Before
    }

    It 'refuses an -OutputPath that is a link to the <Which> folder' -ForEach @(@{ Which = 'gap' }, @{ Which = 'recovery' }) {
        $C = New-Case
        New-Bundle -Dir $C.Gap -Base $script:GapBase -Inventory ([ordered]@{ Version = '3.2.3'; VirtualMachines = @((New-Record 'vm01')) }) -ConsumptionCsv $script:CsvHeader
        New-Bundle -Dir $C.Recovery -Base $script:RecBase -Inventory ([ordered]@{ Version = '3.2.3'; AppServices = @((New-Record 'app01')) })
        $Target = if ($Which -eq 'gap') { $C.Gap } else { $C.Recovery }
        $Link = Join-Path (Split-Path -Parent $C.Output) ('link_' + [guid]::NewGuid().ToString('N'))
        try { $null = New-Item -ItemType SymbolicLink -Path $Link -Target $Target -ErrorAction Stop }
        catch { Set-ItResult -Skipped -Because 'this host cannot make symbolic links'; return }
        $Before = @(Get-ChildItem -LiteralPath $C.Gap, $C.Recovery -File | ForEach-Object { (Get-FileHash -LiteralPath $_.FullName).Hash + ' ' + $_.Name })
        { Merge-RecoveryData -GapBundlePath $C.Gap -RecoveryBundlePath $C.Recovery -OutputPath $Link } | Should -Throw -ExpectedMessage '*is a source bundle folder*Nothing was written*'
        # The reverse spelling: the source given through the link, the output as the real folder.
        if ($Which -eq 'gap')
        {
            { Merge-RecoveryData -GapBundlePath $Link -RecoveryBundlePath $C.Recovery -OutputPath $C.Gap } | Should -Throw -ExpectedMessage '*is a source bundle folder*Nothing was written*'
        }
        @(Get-ChildItem -LiteralPath $C.Gap, $C.Recovery -File | ForEach-Object { (Get-FileHash -LiteralPath $_.FullName).Hash + ' ' + $_.Name }) | Should -Be $Before
    }

    It 'never writes into the gap folder for an -OutputPath of a link, then ..' {
        # A link to a subfolder of the gap folder, then '..'. PowerShell and
        # .NET both read '..' as text, so the guard and every write agree on
        # the link's own parent; the gap folder is never reached.
        $C = New-Case
        New-Bundle -Dir $C.Gap -Base $script:GapBase -Inventory ([ordered]@{ Version = '3.2.3'; VirtualMachines = @((New-Record 'vm01')) }) -ConsumptionCsv $script:CsvHeader
        New-Bundle -Dir $C.Recovery -Base $script:RecBase -Inventory ([ordered]@{ Version = '3.2.3'; AppServices = @((New-Record 'app01')) })
        $Sub = Join-Path $C.Gap 'sub'
        $null = New-Item -ItemType Directory -Path $Sub
        $LinkDir = Join-Path (Split-Path -Parent $C.Output) ('other_' + [guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Path $LinkDir
        $Link = Join-Path $LinkDir 'L'
        try { $null = New-Item -ItemType SymbolicLink -Path $Link -Target $Sub -ErrorAction Stop }
        catch { Set-ItResult -Skipped -Because 'this host cannot make symbolic links'; return }
        $Before = @(Get-ChildItem -LiteralPath $C.Gap, $C.Recovery -File | ForEach-Object { (Get-FileHash -LiteralPath $_.FullName).Hash + ' ' + $_.Name })
        $null = Merge-RecoveryData -GapBundlePath $C.Gap -RecoveryBundlePath $C.Recovery -OutputPath ($Link + [System.IO.Path]::DirectorySeparatorChar + '..')
        @(Get-ChildItem -LiteralPath $C.Gap, $C.Recovery -File | ForEach-Object { (Get-FileHash -LiteralPath $_.FullName).Hash + ' ' + $_.Name }) | Should -Be $Before
        Test-Path -LiteralPath (Join-Path $LinkDir ('Inventory_{0}.json' -f $script:GapBase)) | Should -BeTrue
    }

    It 'merges into an output folder that holds a copy of the <Which> bundle, which is not the source folder' -ForEach @(@{ Which = 'gap' }, @{ Which = 'recovery' }) {
        $C = New-Case
        New-Bundle -Dir $C.Gap -Base $script:GapBase -Inventory ([ordered]@{ Version = '3.2.3'; VirtualMachines = @((New-Record 'vm01')) }) -ConsumptionCsv $script:CsvHeader
        New-Bundle -Dir $C.Recovery -Base $script:RecBase -Inventory ([ordered]@{ Version = '3.2.3'; AppServices = @((New-Record 'app01')) })
        $Source = if ($Which -eq 'gap') { $C.Gap } else { $C.Recovery }
        $null = New-Item -ItemType Directory -Path $C.Output
        Get-ChildItem -LiteralPath $Source -File | Copy-Item -Destination $C.Output
        $Before = @(Get-ChildItem -LiteralPath $C.Gap, $C.Recovery -File | ForEach-Object { (Get-FileHash -LiteralPath $_.FullName).Hash + ' ' + $_.Name })
        $null = Merge-RecoveryData -GapBundlePath $C.Gap -RecoveryBundlePath $C.Recovery -OutputPath $C.Output
        @(Get-ChildItem -LiteralPath $C.Gap, $C.Recovery -File | ForEach-Object { (Get-FileHash -LiteralPath $_.FullName).Hash + ' ' + $_.Name }) | Should -Be $Before
        @(Get-ChildItem -LiteralPath $C.Output -Force -Filter '.rda-merge-probe-*').Count | Should -Be 0 -Because 'the folder check leaves nothing behind'
    }

    It 'refuses an existing -OutputPath whose probe file shows up in the <Which> folder' -ForEach @(@{ Which = 'gap' }, @{ Which = 'recovery' }) {
        # Stands in for a bind mount or mapped drive: the path guard sees two
        # folders, but a file made in the output shows up in the source.
        $C = New-Case
        New-Bundle -Dir $C.Gap -Base $script:GapBase -Inventory ([ordered]@{ Version = '3.2.3'; VirtualMachines = @((New-Record 'vm01')) }) -ConsumptionCsv $script:CsvHeader
        New-Bundle -Dir $C.Recovery -Base $script:RecBase -Inventory ([ordered]@{ Version = '3.2.3'; AppServices = @((New-Record 'app01')) })
        $null = New-Item -ItemType Directory -Path $C.Output
        $script:ProbeSource = if ($Which -eq 'gap') { $C.Gap } else { $C.Recovery }
        Mock Test-Path -ParameterFilter { $LiteralPath -and ([string]$LiteralPath -like ((Join-Path $script:ProbeSource '.rda-merge-probe-') + '*')) } -MockWith { $true }
        $Before = @(Get-ChildItem -LiteralPath $C.Gap, $C.Recovery -File | ForEach-Object { (Get-FileHash -LiteralPath $_.FullName).Hash + ' ' + $_.Name })
        { Merge-RecoveryData -GapBundlePath $C.Gap -RecoveryBundlePath $C.Recovery -OutputPath $C.Output } | Should -Throw -ExpectedMessage '*is a source bundle folder*Nothing was written*'
        @(Get-ChildItem -LiteralPath $C.Output -Force).Count | Should -Be 0 -Because 'the probe is removed and nothing else is written'
        @(Get-ChildItem -LiteralPath $C.Gap, $C.Recovery -File | ForEach-Object { (Get-FileHash -LiteralPath $_.FullName).Hash + ' ' + $_.Name }) | Should -Be $Before
    }

    It 'lets a consumption-only merge run again into the same output folder' {
        # With an empty recovery inventory the merged inventory is byte for
        # byte the gap inventory, under the gap inventory's name.
        $C = New-Case
        New-Bundle -Dir $C.Gap -Base $script:GapBase -Inventory ([ordered]@{ Version = '3.2.3'; VirtualMachines = @((New-Record 'vm01')) }) -ConsumptionCsv $script:CsvHeader
        New-Bundle -Dir $C.Recovery -Base $script:RecBase -Inventory ([ordered]@{ Version = '3.2.3' }) -ConsumptionCsv $script:CsvHeader
        $Before = @(Get-ChildItem -LiteralPath $C.Gap, $C.Recovery -File | ForEach-Object { (Get-FileHash -LiteralPath $_.FullName).Hash + ' ' + $_.Name })
        $null = Merge-RecoveryData -GapBundlePath $C.Gap -RecoveryBundlePath $C.Recovery -OutputPath $C.Output -RecoverConsumption
        $OutCsv = Join-Path $C.Output ('Consumption_{0}.csv' -f $script:GapBase)
        $OutInventory = Join-Path $C.Output ('Inventory_{0}.json' -f $script:GapBase)
        $FirstInventoryHash = (Get-FileHash -LiteralPath $OutInventory).Hash
        'stale' | Out-File -FilePath $OutCsv -Encoding utf8
        'stale' | Out-File -FilePath $OutInventory -Encoding utf8
        $Second = Merge-RecoveryData -GapBundlePath $C.Gap -RecoveryBundlePath $C.Recovery -OutputPath $C.Output -RecoverConsumption
        $Second.ConsumptionSource | Should -Be 'recovery'
        (Get-Content -LiteralPath $OutCsv -Raw) | Should -Not -Match 'stale' -Because 'the second run rewrites the consumption file'
        (Get-FileHash -LiteralPath $OutInventory).Hash | Should -Be $FirstInventoryHash -Because 'the second run rewrites the inventory file'
        @(Get-ChildItem -LiteralPath $C.Output -File -Filter 'Inventory_*.json').Count | Should -Be 1
        @(Get-ChildItem -LiteralPath $C.Output -File -Filter 'Consumption_*.csv').Count | Should -Be 1
        @(Get-ChildItem -LiteralPath $C.Gap, $C.Recovery -File | ForEach-Object { (Get-FileHash -LiteralPath $_.FullName).Hash + ' ' + $_.Name }) | Should -Be $Before
    }

    It 'refuses an -OutputPath under a parent link with a relative target' {
        $C = New-Case
        New-Bundle -Dir $C.Gap -Base $script:GapBase -Inventory ([ordered]@{ Version = '3.2.3'; VirtualMachines = @((New-Record 'vm01')) }) -ConsumptionCsv $script:CsvHeader
        New-Bundle -Dir $C.Recovery -Base $script:RecBase -Inventory ([ordered]@{ Version = '3.2.3'; AppServices = @((New-Record 'app01')) })
        $Parent = Split-Path -Parent $C.Gap
        $Link = Join-Path $Parent ('plink_' + [guid]::NewGuid().ToString('N'))
        # The link's target is written as a relative path ('.'), so it is read from the link's own folder.
        try { $null = New-Item -ItemType SymbolicLink -Path $Link -Target '.' -ErrorAction Stop }
        catch { Set-ItResult -Skipped -Because 'this host cannot make symbolic links'; return }
        $Before = @(Get-ChildItem -LiteralPath $C.Gap, $C.Recovery -File | ForEach-Object { (Get-FileHash -LiteralPath $_.FullName).Hash + ' ' + $_.Name })
        $Out = Join-Path $Link (Split-Path -Leaf $C.Gap)
        { Merge-RecoveryData -GapBundlePath $C.Gap -RecoveryBundlePath $C.Recovery -OutputPath $Out } | Should -Throw -ExpectedMessage '*is a source bundle folder*Nothing was written*'
        @(Get-ChildItem -LiteralPath $C.Gap, $C.Recovery -File | ForEach-Object { (Get-FileHash -LiteralPath $_.FullName).Hash + ' ' + $_.Name }) | Should -Be $Before
    }

    It 'warns once, not twice, when the recovery bundle holds two consumption files under -RecoverConsumption' {
        $C = New-Case
        New-Bundle -Dir $C.Gap -Base $script:GapBase -Inventory ([ordered]@{ Version = '3.2.3'; VirtualMachines = @((New-Record 'vm01')) })
        New-Bundle -Dir $C.Recovery -Base $script:RecBase -Inventory ([ordered]@{ Version = '3.2.3'; AppServices = @((New-Record 'app01')) }) -ConsumptionCsv $script:CsvHeader
        $script:CsvHeader | Out-File -FilePath (Join-Path $C.Recovery 'Consumption_second.csv') -Encoding utf8
        $Result = Merge-RecoveryData -GapBundlePath $C.Gap -RecoveryBundlePath $C.Recovery -OutputPath $C.Output -RecoverConsumption -WarningAction SilentlyContinue
        @($Result.Warnings | Where-Object { $_ -like '*`[Consumption_second.csv`]*' }).Count | Should -Be 1
    }

    It 'writes a canonical header-only CSV when neither bundle has consumption' {
        $C = New-Case
        New-Bundle -Dir $C.Gap -Base $script:GapBase -Inventory ([ordered]@{ Version = '3.2.3'; VirtualMachines = @((New-Record 'vm01')) })
        New-Bundle -Dir $C.Recovery -Base $script:RecBase -Inventory ([ordered]@{ Version = '3.2.3'; AppServices = @((New-Record 'app01')) })

        $null = Merge-RecoveryData -GapBundlePath $C.Gap -RecoveryBundlePath $C.Recovery -OutputPath $C.Output

        $OutCsv = Join-Path $C.Output ('Consumption_{0}.csv' -f $script:GapBase)
        Test-Path -Path $OutCsv | Should -BeTrue
        (Get-Content -Path $OutCsv -Raw).Trim() | Should -Be $script:CsvHeader -Because 'a bundle with no consumption still gets a structurally complete header-only CSV'
    }
}

Describe 'Merge-RecoveryData metrics handling' {

    It 'carries gap metrics forward verbatim by default (MetricsSource = gap)' {
        $C = New-Case
        New-Bundle -Dir $C.Gap -Base $script:GapBase -Inventory ([ordered]@{ Version = '3.2.3'; VirtualMachines = @((New-Record 'vm01')) }) -MetricsFiles @{ '__0' = '{"Metrics":["gap-metric"]}' }
        New-Bundle -Dir $C.Recovery -Base $script:RecBase -Inventory ([ordered]@{ Version = '3.2.3'; AppServices = @((New-Record 'app01')) })

        $Result = Merge-RecoveryData -GapBundlePath $C.Gap -RecoveryBundlePath $C.Recovery -OutputPath $C.Output

        $Result.MetricsSource | Should -Be 'gap'
        $OutMetrics = Join-Path $C.Output ('Metrics_{0}__0.json' -f $script:GapBase)
        Test-Path -Path $OutMetrics | Should -BeTrue
        (Get-Content -Path $OutMetrics -Raw) | Should -Match 'gap-metric'
    }

    It 'replaces and rebases metrics to the gap base under -RecoverMetrics (MetricsSource = recovery)' {
        $C = New-Case
        New-Bundle -Dir $C.Gap -Base $script:GapBase -Inventory ([ordered]@{ Version = '3.2.3'; VirtualMachines = @((New-Record 'vm01')) }) -MetricsFiles @{ '__0' = '{"Metrics":["gap-metric"]}' }
        New-Bundle -Dir $C.Recovery -Base $script:RecBase -Inventory ([ordered]@{ Version = '3.2.3'; VirtualMachines = @((New-Record 'vm01')) }) -MetricsFiles @{ '__0' = '{"Metrics":["rec-metric"]}' }

        $Result = Merge-RecoveryData -GapBundlePath $C.Gap -RecoveryBundlePath $C.Recovery -OutputPath $C.Output -RecoverMetrics

        $Result.MetricsSource | Should -Be 'recovery'
        $Rebased = Join-Path $C.Output ('Metrics_{0}__0.json' -f $script:GapBase)
        Test-Path -Path $Rebased | Should -BeTrue -Because 'recovery metrics are rebased to the output bundle base'
        (Get-Content -Path $Rebased -Raw) | Should -Match 'rec-metric'
        Test-Path -Path (Join-Path $C.Output ('Metrics_{0}__0.json' -f $script:RecBase)) | Should -BeFalse -Because 'the recovery base name must not survive into the output'
    }

    It 'throws when -RecoverMetrics is set but the recovery bundle has no metrics' {
        $C = New-Case
        New-Bundle -Dir $C.Gap -Base $script:GapBase -Inventory ([ordered]@{ Version = '3.2.3'; VirtualMachines = @((New-Record 'vm01')) }) -MetricsFiles @{ '__0' = '{"Metrics":[]}' }
        New-Bundle -Dir $C.Recovery -Base $script:RecBase -Inventory ([ordered]@{ Version = '3.2.3'; VirtualMachines = @((New-Record 'vm01')) })

        { Merge-RecoveryData -GapBundlePath $C.Gap -RecoveryBundlePath $C.Recovery -OutputPath $C.Output -RecoverMetrics } |
            Should -Throw -ExpectedMessage '*has no Metrics_*'
        Test-Path -LiteralPath $C.Output | Should -BeFalse -Because 'nothing is written before the stop'
    }
}

Describe 'Merge-RecoveryData takes the files of its own report only' {
    BeforeAll {
        # The files of another run in the same folder (-OutputDirectory used again), all newer than the
        # report's own: a report of another subscription with the same report name, or another report name.
        function Add-OtherRun
        {
            param([string]$Dir, [string]$Base, $Dictionary)
            $Newer = (Get-Date).AddMinutes(5)
            $Files = @{
                ('Consumption_{0}.csv' -f $Base) = "$script:CsvHeader`n{},Compute,m9,OTHER-METER,eastus,vm,9,Hours,2026-01-01,2026-01-02,/id/other,eastus,,,"
                ('Metrics_{0}__0.json' -f $Base) = '{"Metrics":["other-0","other-0b"]}'
                ('Metrics_{0}__7.json' -f $Base) = '{"Metrics":["other-7"]}'
            }
            if ($null -ne $Dictionary) { $Files['ObfuscationDictionary_{0}.json' -f $Base] = $Dictionary | ConvertTo-Json -Depth 10 }
            foreach ($Name in $Files.Keys)
            {
                $Path = Join-Path $Dir $Name
                [System.IO.File]::WriteAllText($Path, $Files[$Name])
                [System.IO.File]::SetLastWriteTime($Path, $Newer)
            }
        }
        # Every text of the zip, one string an entry name.
        function Get-ZipText([string]$ZipPath)
        {
            $Texts = @{}
            $Zip = [System.IO.Compression.ZipFile]::OpenRead($ZipPath)
            try
            {
                foreach ($Entry in $Zip.Entries)
                {
                    $Reader = [System.IO.StreamReader]::new($Entry.Open())
                    try { $Texts[$Entry.FullName] = $Reader.ReadToEnd() } finally { $Reader.Dispose() }
                }
            }
            finally { $Zip.Dispose() }
            return $Texts
        }
        function New-Pair
        {
            param($Case, [string]$GapBase = $script:GapBase, [string]$RecBase = $script:RecBase)
            $GapCsv = "$script:CsvHeader`n{},Compute,m1,GAP-METER,eastus,vm,1,Hours,2026-01-01,2026-01-02,/id,eastus,,,"
            $RecCsv = "$script:CsvHeader`n{},Compute,m1,REC-METER,eastus,vm,9,Hours,2026-01-01,2026-01-02,/id,eastus,,,"
            New-Bundle -Dir $Case.Gap -Base $GapBase -Inventory ([ordered]@{ Version = '3.2.3'; VirtualMachines = @((New-Record 'vm01')) }) -ConsumptionCsv $GapCsv -MetricsFiles @{ '__0' = '{"Metrics":["gap-0"]}'; '__1' = '{"Metrics":["gap-1"]}' }
            New-Bundle -Dir $Case.Recovery -Base $RecBase -Inventory ([ordered]@{ Version = '3.2.3'; AppServices = @((New-Record 'app01')) }) -ConsumptionCsv $RecCsv -MetricsFiles @{ '__0' = '{"Metrics":["rec-0","rec-0b"]}'; '__12' = '{"Metrics":["rec-12"]}' }
        }
    }

    It 'takes the metrics and the consumption of its own run from a recovery folder that also holds <Case>' -ForEach @(
        @{ Case = 'a run of another subscription with the same report name'; Other = 'RecReport_20260102_000500' }
        @{ Case = 'a run of another report name'; Other = 'Web_20260102_000000' }
        @{ Case = 'a run whose name starts with this one''s'; Other = 'RecReport_20260102_000000_b' }
    ) {
        $C = New-Case
        New-Pair $C
        Add-OtherRun -Dir $C.Recovery -Base $Other

        $Result = Merge-RecoveryData -GapBundlePath $C.Gap -RecoveryBundlePath $C.Recovery -OutputPath $C.Output -RecoverConsumption -RecoverMetrics -WarningAction SilentlyContinue

        $Texts = Get-ZipText $Result.OutputZip
        @($Texts.Keys | Where-Object { $_ -like 'Metrics_*' } | Sort-Object) | Should -Be @(('Metrics_{0}__0.json' -f $script:GapBase), ('Metrics_{0}__12.json' -f $script:GapBase))
        $Texts['Metrics_{0}__0.json' -f $script:GapBase].Trim() | Should -BeExactly '{"Metrics":["rec-0","rec-0b"]}'
        $Texts['Consumption_{0}.csv' -f $script:GapBase] | Should -Match 'REC-METER'
        ($Texts.Values -join "`n") | Should -Not -Match 'other-|OTHER-METER'
        $Said = @($Result.Warnings | Where-Object { $_ -like '*are not named for its report*' })
        $Said | Should -HaveCount 2 -Because ($Result.Warnings -join "`n")
        $Said[0] | Should -BeLike ("1 Consumption file(s) in the recovery bundle '*' are not named for its report '{0}', so it cannot be told whose they are, and they were left out: ``[Consumption_{1}.csv``]. If one belongs to this report, name it 'Consumption_{0}.csv'." -f $script:RecBase, $Other)
        $Said[1] | Should -BeLike ("*``[Metrics_{1}__0.json, Metrics_{1}__7.json``]. If one belongs to this report, name it 'Metrics_{0}__<number>.json'." -f $script:RecBase, $Other)
    }

    It 'finds the files of a report whose name holds signs that mean more in a pattern, on both sides' {
        $C = New-Case
        $GapName = 'Acme (EU)+v1.0_20260101_000000'
        $RecName = 'Acme (EU)+v1.0_20260102_000000'
        New-Pair $C -GapBase $GapName -RecBase $RecName
        # The same name with another character where the period is.
        Add-OtherRun -Dir $C.Recovery -Base 'Acme (EU)+v1x0_20260102_000000'

        $Result = Merge-RecoveryData -GapBundlePath $C.Gap -RecoveryBundlePath $C.Recovery -OutputPath $C.Output -RecoverMetrics -WarningAction SilentlyContinue

        $Texts = Get-ZipText $Result.OutputZip
        @($Texts.Keys | Where-Object { $_ -like 'Metrics_*' } | Sort-Object) | Should -Be @(('Metrics_{0}__0.json' -f $GapName), ('Metrics_{0}__12.json' -f $GapName))
        $Texts['Metrics_{0}__12.json' -f $GapName].Trim() | Should -BeExactly '{"Metrics":["rec-12"]}'
        $Texts['Consumption_{0}.csv' -f $GapName] | Should -Match 'GAP-METER'
        ($Texts.Values -join "`n") | Should -Not -Match 'other-|OTHER-METER'
    }

    It 'carries the metrics and the consumption of its own run from a gap folder that also holds another run' {
        $C = New-Case
        New-Pair $C
        Add-OtherRun -Dir $C.Gap -Base 'GapReport_20260101_000500'

        $Result = Merge-RecoveryData -GapBundlePath $C.Gap -RecoveryBundlePath $C.Recovery -OutputPath $C.Output -WarningAction SilentlyContinue

        $Texts = Get-ZipText $Result.OutputZip
        @($Texts.Keys | Where-Object { $_ -like 'Metrics_*' } | Sort-Object) | Should -Be @(('Metrics_{0}__0.json' -f $script:GapBase), ('Metrics_{0}__1.json' -f $script:GapBase))
        $Texts['Consumption_{0}.csv' -f $script:GapBase] | Should -Match 'GAP-METER'
        ($Texts.Values -join "`n") | Should -Not -Match 'other-|OTHER-METER'
        @($Result.Warnings | Where-Object { $_ -like '*file(s) in the gap bundle*are not named for its report*' }) | Should -HaveCount 2
    }

    It 'stops before it writes anything when <Switch> finds only files of another run, and names them' -ForEach @(
        @{ Switch = '-RecoverMetrics'; Kind = 'Metrics'; Filter = 'Metrics_*'; Names = '*`[Metrics_Web_20260102_000000__0.json, Metrics_Web_20260102_000000__7.json`]*' }
        @{ Switch = '-RecoverConsumption'; Kind = 'Consumption'; Filter = 'Consumption_*'; Names = '*`[Consumption_Web_20260102_000000.csv`]*' }
    ) {
        $C = New-Case
        New-Pair $C
        Get-ChildItem -LiteralPath $C.Recovery -Filter $Filter | Remove-Item
        Add-OtherRun -Dir $C.Recovery -Base 'Web_20260102_000000'
        $Ask = @{ $Switch.TrimStart('-') = $true }
        $Stop = try { $null = Merge-RecoveryData -GapBundlePath $C.Gap -RecoveryBundlePath $C.Recovery -OutputPath $C.Output @Ask -WarningAction SilentlyContinue; '' } catch { $_.Exception.Message }
        $Stop | Should -BeLike ('Merge-RecoveryData: {0} was requested, but *' -f $Switch)
        $Stop | Should -BeLike $Names
        $Stop | Should -BeLike '*Nothing was written.'
        Test-Path -LiteralPath $C.Output | Should -BeFalse
    }

    It 'uses the dictionary of its own run in a masked <Side> folder that also holds another masked run' -ForEach @(@{ Side = 'gap'; Other = 'GapReport_20260101_000500' }, @{ Side = 'recovery'; Other = 'RecReport_20260102_000500' }) {
        $C = New-Case
        $Token = 'prod_11111111-1111-4111-8111-111111111111'
        $OtherToken = 'prod_22222222-2222-4222-8222-222222222222'
        $Real = '/subscriptions/{0}/resourcegroups/rg-app/providers/microsoft.compute/virtualmachines/vm01' -f $script:DocsGuid
        $Record = New-MaskedRecord $Token -MaskedPath
        $Dict = [ordered]@{ GeneratedAt = '2026-01-01 00:00:00'; ResourceIdMap = [ordered]@{ [string]$Record.ID = $Real }; NameMap = [ordered]@{ $Token = 'vm01' } }
        $OtherDict = [ordered]@{ GeneratedAt = '2026-01-01 00:00:00'; ResourceIdMap = [ordered]@{ $OtherToken = '/id/other' } }
        New-Bundle -Dir $C.Gap -Base $script:GapBase -Inventory ([ordered]@{ Version = '3.2.3'; VirtualMachines = @($Record, $Record, $Record) }) -MetricsFiles @{ '__0' = '{"Metrics":["gap-0"]}' } -Dictionary $Dict
        New-Bundle -Dir $C.Recovery -Base $script:RecBase -Inventory ([ordered]@{ Version = '3.2.3'; AppServices = @($Record) }) -MetricsFiles @{ '__0' = '{"Metrics":["rec-0"]}' } -Dictionary $Dict
        Add-OtherRun -Dir $C.$Side -Base $Other -Dictionary $OtherDict

        $Result = Merge-RecoveryData -GapBundlePath $C.Gap -RecoveryBundlePath $C.Recovery -OutputPath $C.Output -RecoverMetrics -WarningAction SilentlyContinue

        $Merged = Get-Content -LiteralPath $Result.OutputDictionary -Raw
        $Merged | Should -Match ([regex]::Escape($Token))
        $Merged | Should -Not -Match ([regex]::Escape($OtherToken))
        ((Get-ZipText $Result.OutputZip).Values -join "`n") | Should -Not -Match 'other-'
    }
}

Describe 'Merge-RecoveryData never replaces data with an empty or unreadable file' {
    BeforeAll {
        $script:Rows = { param([string]$Meter, [int]$Count) @($script:CsvHeader; 1..$Count | ForEach-Object { "{},Compute,m$_,$Meter,eastus,vm,1,Hours,2026-01-01,2026-01-02,/id$_,eastus,,," }) -join "`n" }
        function New-DataPair
        {
            param($Case, [hashtable]$GapMetrics = @{ '__0' = '{"Metrics":["gap-0","gap-1"]}' }, [hashtable]$RecMetrics = @{ '__0' = '{"Metrics":["rec-0","rec-1"]}' }, [string]$GapCsv = (& $script:Rows 'GAP-METER' 2), [string]$RecCsv = (& $script:Rows 'REC-METER' 2))
            New-Bundle -Dir $Case.Gap -Base $script:GapBase -Inventory ([ordered]@{ Version = '3.2.3'; VirtualMachines = @((New-Record 'vm01')) }) -ConsumptionCsv $GapCsv
            New-Bundle -Dir $Case.Recovery -Base $script:RecBase -Inventory ([ordered]@{ Version = '3.2.3'; AppServices = @((New-Record 'app01')) }) -ConsumptionCsv $RecCsv
            foreach ($Side in @($Case.Gap, $script:GapBase, $GapMetrics), @($Case.Recovery, $script:RecBase, $RecMetrics))
            {
                foreach ($Suffix in $Side[2].Keys) { [System.IO.File]::WriteAllText((Join-Path $Side[0] ('Metrics_{0}{1}.json' -f $Side[1], $Suffix)), $Side[2][$Suffix]) }
            }
        }
        # The text of each metrics file: per suffix the number of good records and of failed queries.
        function Get-MetricText([string]$Mark, [hashtable]$Counts)
        {
            $Texts = @{}
            foreach ($Suffix in $Counts.Keys)
            {
                $Good = @(for ($i = 0; $i -lt $Counts[$Suffix][0]; $i++) { [ordered]@{ ID = "$Mark$Suffix-$i"; MetricValue = 42.5; MetricError = $false; MetricSeries = @(42.5) } })
                $Failed = @(for ($i = 0; $i -lt $Counts[$Suffix][1]; $i++) { [ordered]@{ ID = "$Mark$Suffix-failed-$i"; MetricValue = 0; MetricError = $true; MetricSeries = $null } })
                $Texts[$Suffix] = ConvertTo-Json -InputObject @{ Metrics = @($Good + $Failed) } -Depth 5 -Compress
            }
            $Texts
        }
        # The metrics files of the merged bundle and their text, as one line each.
        function Get-OutMetrics([string]$Folder)
        {
            @(Get-ChildItem -LiteralPath $Folder -Filter 'Metrics_*.json' | Sort-Object Name | ForEach-Object { $_.Name.Replace(('Metrics_{0}' -f $script:GapBase), '') + ' ' + [System.IO.File]::ReadAllText($_.FullName) })
        }
    }

    It 'keeps the gap metrics when the recovery metrics file <Case>, and says so' -ForEach @(
        @{ Case = 'has no byte'; Text = ''; Why = 'it is empty (0 bytes)' }
        @{ Case = 'holds no record'; Text = '{"Metrics":[]}'; Why = 'it holds no metric record' }
        @{ Case = 'is cut off'; Text = '{"Metrics":["rec-0","re'; Why = 'it cannot be read as a metrics file (*)' }
        @{ Case = 'is other JSON'; Text = '{"error":"x"}'; Why = 'it cannot be read as a metrics file (*)' }
        @{ Case = 'has Metrics with no value'; Text = '{"Metrics":null}'; Why = 'it cannot be read as a metrics file (*)' }
    ) {
        $C = New-Case
        New-DataPair $C -RecMetrics @{ '__0' = $Text }
        $Result = Merge-RecoveryData -GapBundlePath $C.Gap -RecoveryBundlePath $C.Recovery -OutputPath $C.Output -RecoverMetrics -WarningAction SilentlyContinue
        Get-OutMetrics $C.Output | Should -Be @('__0.json {"Metrics":["gap-0","gap-1"]}')
        $Result.MetricsSource | Should -Be 'gap'
        $Result.Warnings | Should -HaveCount 2 -Because ($Result.Warnings -join "`n")
        $Result.Warnings[0] | Should -BeLike ("the recovery metrics file 'Metrics_{0}__0.json' was left out: {1}." -f $script:RecBase, $Why)
        $Result.Warnings[1] | Should -Be 'no recovery metrics were taken: the files that can be read hold 0 good record(s) and 0 of failed queries, the gap bundle''s 2 good. The merged report keeps the gap bundle''s metrics.'
        $Result.MergedServiceKeys | Should -Be @('AppServices') -Because 'the inventory is still spliced'
    }

    It 'leaves a file with no data out of the recovery metrics, and <Case>' -ForEach @(
        @{ Case = 'takes the others when they hold as much as the gap bundle'; Rec = @{ '__0' = ''; '__1' = '{"Metrics":["rec-0","rec-1"]}' }; Source = 'recovery'; Out = @('__1.json {"Metrics":["rec-0","rec-1"]}') }
        @{ Case = 'keeps the gap bundle''s when the others hold less'; Rec = @{ '__0' = '{"Metrics":["rec-0"'; '__1' = '{"Metrics":["rec-1"]}' }; Source = 'gap'; Out = @('__0.json {"Metrics":["gap-0","gap-1"]}') }
    ) {
        $C = New-Case
        New-DataPair $C -RecMetrics $Rec
        $Result = Merge-RecoveryData -GapBundlePath $C.Gap -RecoveryBundlePath $C.Recovery -OutputPath $C.Output -RecoverMetrics -WarningAction SilentlyContinue
        Get-OutMetrics $C.Output | Should -Be $Out
        $Result.MetricsSource | Should -Be $Source
        $Result.Warnings[0] | Should -BeLike "the recovery metrics file '*__0.json' was left out: *"
    }

    It 'takes the recovery metrics when the gap bundle <Case>' -ForEach @(
        @{ Case = 'has none'; Gap = @{} }
        @{ Case = 'has an empty file'; Gap = @{ '__0' = '' } }
        @{ Case = 'has a file that is cut off'; Gap = @{ '__0' = '{"Metrics":["gap-0"' } }
    ) {
        $C = New-Case
        New-DataPair $C -GapMetrics $Gap -RecMetrics @{ '__0' = '{"Metrics":["rec-0"]}' }
        $Result = Merge-RecoveryData -GapBundlePath $C.Gap -RecoveryBundlePath $C.Recovery -OutputPath $C.Output -RecoverMetrics -WarningAction SilentlyContinue
        Get-OutMetrics $C.Output | Should -Be @('__0.json {"Metrics":["rec-0"]}')
        $Result.MetricsSource | Should -Be 'recovery'
        @($Result.Warnings | Where-Object { $_ -like '*left out*' -or $_ -like '*FEWER*' }) | Should -HaveCount 0
    }

    It 'says that the recovery metrics hold fewer records than the gap bundle''s when it replaces them' {
        $C = New-Case
        New-DataPair $C -RecMetrics @{ '__0' = '{"Metrics":["rec-0"]}' }
        $Result = Merge-RecoveryData -GapBundlePath $C.Gap -RecoveryBundlePath $C.Recovery -OutputPath $C.Output -RecoverMetrics -WarningAction SilentlyContinue
        $Result.MetricsSource | Should -Be 'recovery'
        @($Result.Warnings | Where-Object { $_ -like 'the recovery metrics hold FEWER records than the gap bundle''s (1 vs 2)*' }) | Should -HaveCount 1
    }

    It 'keeps the gap metrics when <Case>, and says how many are good' -ForEach @(
        @{ Case = 'every query of the recovery failed'; Gap = @{ '__0' = @(6, 0) }; Rec = @{ '__0' = @(0, 6) }; Counts = @(0, 6, 6) }
        @{ Case = 'half of the recovery''s queries failed, in one file'; Gap = @{ '__0' = @(6, 0) }; Rec = @{ '__0' = @(3, 3) }; Counts = @(3, 3, 6) }
        @{ Case = 'half of the recovery''s queries failed, in a file of their own'; Gap = @{ '__0' = @(6, 0) }; Rec = @{ '__0' = @(3, 0); '__1' = @(0, 3) }; Counts = @(3, 3, 6) }
        @{ Case = 'the recovery has more records and fewer good ones'; Gap = @{ '__0' = @(4, 0); '__1' = @(2, 0) }; Rec = @{ '__0' = @(5, 9) }; Counts = @(5, 9, 6) }
        @{ Case = 'the recovery has fewer good ones than a gap bundle with failed queries'; Gap = @{ '__0' = @(5, 1) }; Rec = @{ '__0' = @(4, 2) }; Counts = @(4, 2, 5) }
        @{ Case = 'every query of both failed'; Gap = @{ '__0' = @(0, 6) }; Rec = @{ '__0' = @(0, 6) }; Counts = @(0, 6, 0) }
    ) {
        $C = New-Case
        New-DataPair $C -GapMetrics (Get-MetricText 'gap' $Gap) -RecMetrics (Get-MetricText 'rec' $Rec)
        $Result = Merge-RecoveryData -GapBundlePath $C.Gap -RecoveryBundlePath $C.Recovery -OutputPath $C.Output -RecoverMetrics -WarningAction SilentlyContinue
        $Result.MetricsSource | Should -Be 'gap'
        $Want = Get-MetricText 'gap' $Gap
        Get-OutMetrics $C.Output | Should -Be @($Want.Keys | Sort-Object | ForEach-Object { $_ + '.json ' + $Want[$_] })
        $Result.Warnings | Should -Be @(('no recovery metrics were taken: the files that can be read hold {0} good record(s) and {1} of failed queries, the gap bundle''s {2} good. The merged report keeps the gap bundle''s metrics.' -f $Counts))
    }

    It 'takes the recovery metrics when <Case>, its failed queries too, and says how many failed' -ForEach @(
        @{ Case = 'every query of the gap run failed and none of the recovery'; Gap = @(0, 6); Rec = @{ '__0' = @(6, 0) }; Said = $null; NotCarried = $false }
        @{ Case = 'every query of the gap run failed and most of the recovery'; Gap = @(0, 6); Rec = @{ '__0' = @(1, 5) }; Said = '5 of the 6'; NotCarried = $false }
        @{ Case = 'the gap run has more failed queries'; Gap = @(3, 3); Rec = @{ '__0' = @(5, 1) }; Said = '1 of the 6'; NotCarried = $true }
        @{ Case = 'both have as many good records and some failed'; Gap = @(3, 3); Rec = @{ '__0' = @(3, 3) }; Said = '3 of the 6'; NotCarried = $true }
        @{ Case = 'both have as many good records and the failed ones are in a file of their own'; Gap = @(3, 0); Rec = @{ '__0' = @(3, 0); '__1' = @(0, 2) }; Said = '2 of the 5'; NotCarried = $true }
        @{ Case = 'both have as many good records and none failed'; Gap = @(3, 0); Rec = @{ '__0' = @(3, 0) }; Said = $null; NotCarried = $false }
    ) {
        $C = New-Case
        New-DataPair $C -GapMetrics (Get-MetricText 'gap' @{ '__0' = $Gap }) -RecMetrics (Get-MetricText 'rec' $Rec)
        $Result = Merge-RecoveryData -GapBundlePath $C.Gap -RecoveryBundlePath $C.Recovery -OutputPath $C.Output -RecoverMetrics -WarningAction SilentlyContinue
        $Result.MetricsSource | Should -Be 'recovery'
        $Want = Get-MetricText 'rec' $Rec
        Get-OutMetrics $C.Output | Should -Be @($Want.Keys | Sort-Object | ForEach-Object { $_ + '.json ' + $Want[$_] })
        $Lines = @($Result.Warnings | Where-Object { $_ -like '*failed*' })
        if ($null -eq $Said) { $Lines | Should -HaveCount 0 -Because ($Lines -join "`n") }
        else
        {
            $Text = $Said + ' metric queries in the recovery metrics failed; their records are in the merged report with MetricError set.'
            if ($NotCarried) { $Text += ' The gap bundle may hold good records for those queries; they are not carried over.' }
            $Lines | Should -Be @($Text)
        }
        @($Result.Warnings | Where-Object { $_ -like '*FEWER*' }) | Should -HaveCount 0
    }

    It 'replaces with fewer good records and says so when no query of the recovery failed, the gap bundle''s failed ones counted' {
        $C = New-Case
        New-DataPair $C -GapMetrics (Get-MetricText 'gap' @{ '__0' = @(6, 2) }) -RecMetrics (Get-MetricText 'rec' @{ '__0' = @(4, 0) })
        $Result = Merge-RecoveryData -GapBundlePath $C.Gap -RecoveryBundlePath $C.Recovery -OutputPath $C.Output -RecoverMetrics -WarningAction SilentlyContinue
        $Result.MetricsSource | Should -Be 'recovery'
        @($Result.Warnings | Where-Object { $_ -like 'the recovery metrics hold FEWER records than the gap bundle''s (4 vs 8)*' }) | Should -HaveCount 1
        @($Result.Warnings | Where-Object { $_ -like '*failed*' }) | Should -HaveCount 0
    }

    It 'keeps the gap consumption when the recovery CSV <Case>, and says so' -ForEach @(
        @{ Case = 'holds only the header'; Text = $null; Why = 'it holds no usage row' }
        @{ Case = 'has no byte'; Text = ''; Why = 'it holds no usage row' }
        @{ Case = 'cannot be read as a CSV'; Text = "A,A`n1,2"; Why = 'it cannot be read (*)' }
    ) {
        $C = New-Case
        New-DataPair $C
        $Name = 'Consumption_{0}.csv' -f $script:RecBase
        [System.IO.File]::WriteAllText((Join-Path $C.Recovery $Name), $(if ($null -eq $Text) { $script:CsvHeader } else { $Text }))
        $Before = [System.IO.File]::ReadAllText((Join-Path $C.Gap ('Consumption_{0}.csv' -f $script:GapBase)))
        $Result = Merge-RecoveryData -GapBundlePath $C.Gap -RecoveryBundlePath $C.Recovery -OutputPath $C.Output -RecoverConsumption -WarningAction SilentlyContinue
        [System.IO.File]::ReadAllText((Join-Path $C.Output ('Consumption_{0}.csv' -f $script:GapBase))) | Should -BeExactly $Before
        $Result.ConsumptionSource | Should -Be 'gap'
        $Result.Warnings | Should -HaveCount 1 -Because ($Result.Warnings -join "`n")
        $Result.Warnings[0] | Should -BeLike ("the recovery consumption CSV '{0}' was left out: {1}. The merged report keeps the gap bundle's consumption." -f $Name, $Why)
    }

    It 'takes the recovery consumption when the gap bundle has <Case>' -ForEach @(@{ Case = 'none'; Has = $false }, @{ Case = 'a CSV with no row'; Has = $true }) {
        $C = New-Case
        New-DataPair $C -GapCsv $script:CsvHeader
        if (-not $Has) { Remove-Item -LiteralPath (Join-Path $C.Gap ('Consumption_{0}.csv' -f $script:GapBase)) }
        $Result = Merge-RecoveryData -GapBundlePath $C.Gap -RecoveryBundlePath $C.Recovery -OutputPath $C.Output -RecoverConsumption -WarningAction SilentlyContinue
        $Result.ConsumptionSource | Should -Be 'recovery'
        [System.IO.File]::ReadAllText((Join-Path $C.Output ('Consumption_{0}.csv' -f $script:GapBase))) | Should -Match 'REC-METER'
        $Result.Warnings | Should -HaveCount 0
    }

    It 'writes the header alone when neither side has a usage row, and the recovery CSV <Case>' -ForEach @(
        @{ Case = 'holds only the header'; Empty = $false; Source = 'recovery'; Said = 0 }
        @{ Case = 'has no byte'; Empty = $true; Source = 'gap'; Said = 1 }
    ) {
        $C = New-Case
        New-DataPair $C -GapCsv $script:CsvHeader -RecCsv $script:CsvHeader
        if ($Empty) { [System.IO.File]::WriteAllText((Join-Path $C.Recovery ('Consumption_{0}.csv' -f $script:RecBase)), '') }
        $Result = Merge-RecoveryData -GapBundlePath $C.Gap -RecoveryBundlePath $C.Recovery -OutputPath $C.Output -RecoverConsumption -WarningAction SilentlyContinue
        [System.IO.File]::ReadAllText((Join-Path $C.Output ('Consumption_{0}.csv' -f $script:GapBase))).Trim() | Should -BeExactly $script:CsvHeader
        $Result.ConsumptionSource | Should -Be $Source
        @($Result.Warnings | Where-Object { $_ -like '*left out*' }) | Should -HaveCount $Said
    }
}

Describe 'Merge-RecoveryData masking guards (stop before anything is written)' {

    It 'stops when the recovery dictionary shares no ResourceIdMap token with the gap (unseeded recovery)' {
        $C = New-Case
        $GapDict = [ordered]@{ GeneratedAt = '2026-01-01 00:00:00'; ResourceIdMap = [ordered]@{ 'prod_gapTok' = '/id/gap' } }
        $RecDict = [ordered]@{ GeneratedAt = '2026-01-02 00:00:00'; ResourceIdMap = [ordered]@{ 'prod_recTok' = '/id/rec' } }
        New-Bundle -Dir $C.Gap -Base $script:GapBase -Inventory ([ordered]@{ Version = '3.2.3'; VirtualMachines = @((New-Record 'vm01')) }) -Dictionary $GapDict
        New-Bundle -Dir $C.Recovery -Base $script:RecBase -Inventory ([ordered]@{ Version = '3.2.3'; AppServices = @((New-Record 'app01')) }) -Dictionary $RecDict

        { Merge-RecoveryData -GapBundlePath $C.Gap -RecoveryBundlePath $C.Recovery -OutputPath $C.Output -WarningAction SilentlyContinue } |
            Should -Throw -ExpectedMessage '*share no ResourceIdMap token*-ObfuscationDictionary*'
        Test-Path -Path $C.Output | Should -BeFalse -Because 'the stop comes before the output folder is made, so nothing is left for the next run to trip on'
    }

    # The advice follows the gap dictionary: a recovery run keeps a masked path, and
    # drops the flat ids an older version wrote, so with those only a new gap bundle helps.
    It 'says to <Advice> when the gap dictionary holds <Form>, recovery <Recovery>' -ForEach @(
        @{ Form = 'masked paths'; Flat = $false; Advice = 'run the recovery with the gap dictionary'; Recovery = 'with another dictionary'; Dict = $true }
        @{ Form = 'the flat ids of an older version'; Flat = $true; Advice = 'collect the gap bundle again'; Recovery = 'with another dictionary'; Dict = $true }
        @{ Form = 'masked paths'; Flat = $false; Advice = 'run the recovery with the gap dictionary'; Recovery = 'without a dictionary'; Dict = $false }
        @{ Form = 'the flat ids of an older version'; Flat = $true; Advice = 'collect the gap bundle again'; Recovery = 'without a dictionary'; Dict = $false }
    ) {
        $C = New-Case
        $IdMap = [ordered]@{}
        foreach ($Name in 'vm01', 'vm02')
        {
            $Masked = if ($Flat) { 'prod_{0}' -f [guid]::NewGuid() } else { '/subscriptions/prod_{0}/resourceGroups/prod_{1}/providers/Microsoft.Compute/virtualMachines/prod_{2}' -f [guid]::NewGuid(), [guid]::NewGuid(), [guid]::NewGuid() }
            $IdMap[$Masked] = (New-Record $Name).ID
        }
        New-Bundle -Dir $C.Gap -Base $script:GapBase -Inventory ([ordered]@{ Version = '3.2.3'; VirtualMachines = @((New-Record 'vm01')) }) -Dictionary ([ordered]@{ GeneratedAt = '2026-01-01 00:00:00'; ResourceIdMap = $IdMap })
        $RecInv = [ordered]@{ Version = '3.2.3'; AppServices = @((New-Record 'app01')) }
        if ($Dict) { New-Bundle -Dir $C.Recovery -Base $script:RecBase -Inventory $RecInv -Dictionary ([ordered]@{ GeneratedAt = '2026-01-02 00:00:00'; ResourceIdMap = [ordered]@{ ('prod_{0}' -f [guid]::NewGuid()) = '/id/rec' } }) }
        else { New-Bundle -Dir $C.Recovery -Base $script:RecBase -Inventory $RecInv }

        $Thrown = ''
        try { $null = Merge-RecoveryData -GapBundlePath $C.Gap -RecoveryBundlePath $C.Recovery -OutputPath $C.Output -WarningAction SilentlyContinue } catch { $Thrown = $_.Exception.Message }

        $Thrown | Should -BeLike $(if ($Dict) { '*share no ResourceIdMap token*' } else { '*has no ObfuscationDictionary*' })
        $UseGapDictionary = '*Re-run the recovery with -Obfuscate -ObfuscationDictionary*'
        $CollectAgain = "*older version*Collect the gap bundle again with -Obfuscate into a new folder*run the recovery with -Obfuscate -ObfuscationDictionary and the new gap bundle's ObfuscationDictionary_*"
        if ($Flat)
        {
            $Thrown | Should -BeLike $CollectAgain
            $Thrown | Should -Not -BeLike $UseGapDictionary
        }
        else
        {
            $Thrown | Should -BeLike $UseGapDictionary
            $Thrown | Should -Not -BeLike '*older version*'
            # The gap can hold ids of today's form that the seeded run still drops (two maskings merged
            # into one bundle): the same words would then lead back here, so they name the way out too.
            $Thrown | Should -BeLike "*If the recovery already used that dictionary, collect the gap bundle again with -Obfuscate into a new folder, then run the recovery with the new bundle's dictionary.*"
        }
        Test-Path -Path $C.Output | Should -BeFalse
    }

    # The merge does not load ResourceInventory.ps1, so it has its own form of the rule
    # that decides which seeded ids a run drops. This holds the two to the same answers.
    It 'takes a seeded id for dropped when the seed check of ResourceInventory.ps1 drops it (<Case>)' -ForEach @(
        @{ Case = 'a flat id of a resource'; Real = '/subscriptions/{0}/resourceGroups/rg-app/providers/Microsoft.Compute/virtualMachines/vm01'; Masked = '{1}' }
        @{ Case = 'a flat id of a child resource'; Real = '/subscriptions/{0}/resourceGroups/rg-app/providers/Microsoft.Sql/servers/srv/databases/db'; Masked = '{1}' }
        @{ Case = 'a flat id of a tenant-scope resource'; Real = '/providers/Microsoft.Capacity/reservationOrders/ro-a'; Masked = '{1}' }
        @{ Case = 'another word in the flat id'; Real = '/subscriptions/{0}/resourceGroups/rg-app/providers/Microsoft.Compute/virtualMachines/vm01'; Masked = 'obfuscated_{0}' }
        @{ Case = 'a flat id of a value that is no path'; Real = 'https://vault.example/secrets/s1'; Masked = '{1}' }
        @{ Case = 'another word in the flat id of a value that is no path'; Real = 'https://vault.example/secrets/s1'; Masked = 'obfuscated_{0}' }
        @{ Case = 'a masked path'; Real = '/subscriptions/{0}/resourceGroups/rg-app/providers/Microsoft.Compute/virtualMachines/vm01'; Masked = '/subscriptions/{1}/resourceGroups/{1}/providers/Microsoft.Compute/virtualMachines/{1}' }
        @{ Case = 'a path that kept the name $system'; Real = '/subscriptions/{0}/resourceGroups/rg-app/providers/Microsoft.ServiceBus/namespaces/sb-a/topics/$system'; Masked = '/subscriptions/{1}/resourceGroups/{1}/providers/Microsoft.ServiceBus/namespaces/{1}/topics/$system' }
        @{ Case = 'a path that kept a parent $System'; Real = '/subscriptions/{0}/resourceGroups/rg-app/providers/Microsoft.ServiceBus/namespaces/$System/topics/t-a'; Masked = '/subscriptions/{1}/resourceGroups/{1}/providers/Microsoft.ServiceBus/namespaces/$System/topics/{1}' }
        @{ Case = 'a masked path of a resource named $system'; Real = '/subscriptions/{0}/resourceGroups/rg-app/providers/Microsoft.ServiceBus/namespaces/$system'; Masked = '/subscriptions/{1}/resourceGroups/{1}/providers/Microsoft.ServiceBus/namespaces/{1}' }
        @{ Case = 'a flat id of a tenant-scope resource named $system'; Real = '/providers/Microsoft.Capacity/reservationOrders/$system'; Masked = '{1}' }
        @{ Case = 'a path of an id with an empty part'; Real = '/subscriptions/{0}/resourceGroups/rg-app/providers//Microsoft.KeyVault/vaults/kv-a'; Masked = '/subscriptions/{1}/resourceGroups/{1}/providers//{1}/vaults/kv-a' }
        @{ Case = 'a flat id of an id with an empty part'; Real = '/subscriptions/{0}/resourceGroups/rg-app/providers//Microsoft.KeyVault/vaults/kv-a'; Masked = '{1}' }
        @{ Case = 'a path of an id with a slash at its end'; Real = '/subscriptions/{0}/resourceGroups/rg-app/providers/Microsoft.KeyVault/vaults/kv-a/'; Masked = '/subscriptions/{1}/resourceGroups/{1}/providers/Microsoft.KeyVault/vaults/{1}/' }
        @{ Case = 'a flat id of an id with an odd count of parts'; Real = '/subscriptions/{0}/resourceGroups/rg-app/providers/Microsoft.KeyVault/vaults/kv-a/kvb'; Masked = '{1}' }
        @{ Case = 'a flat id of a tenant-scope type with no name'; Real = '/providers/Microsoft.Capacity/reservationOrders'; Masked = '{1}' }
        @{ Case = 'a masked path with an empty group'; Real = '/subscriptions/{0}/resourceGroups//providers/Microsoft.Web/sites/app-a'; Masked = '/subscriptions/{1}/resourceGroups//providers/Microsoft.Web/sites/{1}' }
        @{ Case = 'a flat id of a subscription'; Real = '/subscriptions/{0}'; Masked = '{1}' }
        @{ Case = 'a masked tenant-scope path'; Real = '/providers/Microsoft.Capacity/reservationOrders/ro-a'; Masked = '/providers/Microsoft.Capacity/reservationOrders/{1}' }
    ) {
        $Ast = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path (Split-Path $PSScriptRoot -Parent) 'ResourceInventory.ps1'), [ref]$null, [ref]$null)
        foreach ($Name in 'Test-RdaIdPathMaskable', 'Test-ObfuscatedIdShape')
        {
            $Fn = @($Ast.FindAll({ param($N) $N -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $N.Name -eq $Name }, $false))
            $Fn.Count | Should -Be 1
            . ([scriptblock]::Create($Fn[0].Extent.Text))
        }
        $RealId = $Real -f $script:DocsGuid
        $MaskedId = $Masked -f $script:DocsGuid, ('prod_' + $script:DocsGuid)
        # The seed check's own two branches.
        $Dropped = if (-not (Test-RdaIdPathMaskable -ResourceId $RealId)) { $MaskedId -cnotmatch '^(prod|nonprod)_[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' }
        else { -not (Test-ObfuscatedIdShape -RealId $RealId -MaskedId $MaskedId) }

        Test-RecoverySeedDropped -ResourceIdMap ([pscustomobject]@{ $MaskedId = $RealId }) | Should -Be $Dropped
        # One id that is kept is enough for the two dictionaries to share it.
        $Kept = '/subscriptions/prod_{0}/resourceGroups/prod_{0}/providers/Microsoft.Compute/disks/prod_{0}' -f $script:DocsGuid
        Test-RecoverySeedDropped -ResourceIdMap ([pscustomobject]@{ $MaskedId = $RealId; $Kept = (New-Record 'disk01').ID }) | Should -BeFalse
    }

    It 'stops even under -ErrorAction SilentlyContinue when no ResourceIdMap token is shared' {
        $C = New-Case
        $GapDict = [ordered]@{ GeneratedAt = '2026-01-01 00:00:00'; ResourceIdMap = [ordered]@{ 'prod_gapTok' = '/id/gap' } }
        $RecDict = [ordered]@{ GeneratedAt = '2026-01-02 00:00:00'; ResourceIdMap = [ordered]@{ 'prod_recTok' = '/id/rec' } }
        New-Bundle -Dir $C.Gap -Base $script:GapBase -Inventory ([ordered]@{ Version = '3.2.3'; VirtualMachines = @((New-Record 'vm01')) }) -Dictionary $GapDict
        New-Bundle -Dir $C.Recovery -Base $script:RecBase -Inventory ([ordered]@{ Version = '3.2.3'; AppServices = @((New-Record 'app01')) }) -Dictionary $RecDict

        { Merge-RecoveryData -GapBundlePath $C.Gap -RecoveryBundlePath $C.Recovery -OutputPath $C.Output -ErrorAction SilentlyContinue -WarningAction SilentlyContinue } |
            Should -Throw -ExpectedMessage '*share no ResourceIdMap token*'
        Test-Path -Path $C.Output | Should -BeFalse
    }

    It 'stops when only the gap bundle has a dictionary, naming the recovery bundle' {
        $C = New-Case
        $GapDict = [ordered]@{ GeneratedAt = '2026-01-01 00:00:00'; ResourceIdMap = [ordered]@{ 'prod_gapTok' = '/id/gap' } }
        New-Bundle -Dir $C.Gap -Base $script:GapBase -Inventory ([ordered]@{ Version = '3.2.3'; VirtualMachines = @((New-Record 'vm01')) }) -Dictionary $GapDict
        New-Bundle -Dir $C.Recovery -Base $script:RecBase -Inventory ([ordered]@{ Version = '3.2.3'; AppServices = @((New-Record 'app01')) })

        { Merge-RecoveryData -GapBundlePath $C.Gap -RecoveryBundlePath $C.Recovery -OutputPath $C.Output -WarningAction SilentlyContinue } |
            Should -Throw -ExpectedMessage ('*recovery bundle ''{0}'' has no ObfuscationDictionary*-Obfuscate -ObfuscationDictionary*' -f $C.Recovery)
        Test-Path -Path $C.Output | Should -BeFalse -Because 'no file may be written or zipped when real values could ship in a masked bundle'
    }

    It 'stops when only the recovery bundle has a dictionary, naming the gap bundle' {
        $C = New-Case
        $RecDict = [ordered]@{ GeneratedAt = '2026-01-02 00:00:00'; ResourceIdMap = [ordered]@{ 'prod_recTok' = '/id/rec' } }
        New-Bundle -Dir $C.Gap -Base $script:GapBase -Inventory ([ordered]@{ Version = '3.2.3'; VirtualMachines = @((New-Record 'vm01')) })
        New-Bundle -Dir $C.Recovery -Base $script:RecBase -Inventory ([ordered]@{ Version = '3.2.3'; AppServices = @((New-Record 'app01')) }) -Dictionary $RecDict

        { Merge-RecoveryData -GapBundlePath $C.Gap -RecoveryBundlePath $C.Recovery -OutputPath $C.Output -WarningAction SilentlyContinue } |
            Should -Throw -ExpectedMessage ('*gap bundle ''{0}'' has no ObfuscationDictionary*-Obfuscate*into a new folder*' -f $C.Gap)
        Test-Path -Path $C.Output | Should -BeFalse
    }

    # Without the recovery's dictionary the new gap bundle would share no id with it, and the merge would stop once more.
    It 'says to re-run a gap that was not masked with the recovery''s dictionary, so one re-run is enough' {
        $C = New-Case
        $RecDict = [ordered]@{ GeneratedAt = '2026-01-02 00:00:00'; ResourceIdMap = [ordered]@{ 'prod_recTok' = '/id/rec' } }
        New-Bundle -Dir $C.Gap -Base $script:GapBase -Inventory ([ordered]@{ Version = '3.2.3'; VirtualMachines = @((New-Record 'vm01')) })
        New-Bundle -Dir $C.Recovery -Base $script:RecBase -Inventory ([ordered]@{ Version = '3.2.3'; AppServices = @((New-Record 'app01')) }) -Dictionary $RecDict
        $DictPath = @(Get-ChildItem -LiteralPath $C.Recovery -Filter 'ObfuscationDictionary_*.json')[0].FullName

        { Merge-RecoveryData -GapBundlePath $C.Gap -RecoveryBundlePath $C.Recovery -OutputPath $C.Output -WarningAction SilentlyContinue } |
            Should -Throw -ExpectedMessage ("*re-run the gap bundle with -Obfuscate -ObfuscationDictionary '{0}', or re-run the recovery without -Obfuscate*" -f $DictPath)
    }

    It 'stops when neither bundle has a dictionary but the <Masked> inventory holds masked tokens, naming it' -ForEach @(
        @{ Masked = 'gap'; MaskedPath = $true },
        @{ Masked = 'gap'; MaskedPath = $false },
        @{ Masked = 'recovery'; MaskedPath = $true },
        @{ Masked = 'gap and recovery'; MaskedPath = $true }
    ) {
        $C = New-Case
        # A masked run's dictionary sits in its report folder, outside the zip; a bundle taken from the zip alone has none.
        $GapRecord = if ($Masked -match 'gap') { New-MaskedRecord ('prod_' + [guid]::NewGuid().ToString()) -MaskedPath:$MaskedPath } else { New-Record 'vm01' }
        $RecRecord = if ($Masked -match 'recovery') { New-MaskedRecord ('nonprod_' + [guid]::NewGuid().ToString()) -MaskedPath:$MaskedPath } else { New-Record 'app01' }
        # A plain row first: one masked row is enough to stop.
        New-Bundle -Dir $C.Gap -Base $script:GapBase -Inventory ([ordered]@{ Version = '3.2.3'; Disk = @((New-Record 'disk01')); VirtualMachines = @($GapRecord) })
        New-Bundle -Dir $C.Recovery -Base $script:RecBase -Inventory ([ordered]@{ Version = '3.2.3'; AppServices = @($RecRecord) })
        $GapPart = "the gap bundle '{0}' (1 masked token(s) in 'Inventory_{1}.json')" -f $C.Gap, $script:GapBase
        $RecPart = "the recovery bundle '{0}' (1 masked token(s) in 'Inventory_{1}.json')" -f $C.Recovery, $script:RecBase
        $Found = switch ($Masked) { 'gap' { $GapPart } 'recovery' { $RecPart } default { $GapPart + ' and ' + $RecPart } }

        $Thrown = $null
        try { $null = Merge-RecoveryData -GapBundlePath $C.Gap -RecoveryBundlePath $C.Recovery -OutputPath $C.Output -WarningAction SilentlyContinue }
        catch { $Thrown = $_.Exception.Message }

        $Thrown | Should -BeExactly ("Merge-RecoveryData: neither bundle has an ObfuscationDictionary_*.json, but masked names and ids were found in {0}. Merged without a dictionary, masked rows could sit next to real names and ids, and could not be revealed. Nothing was written to '{1}'. Put each masked run's ObfuscationDictionary_*.json back in its bundle folder (a masked run writes it in its report folder, outside the report zip), then run this merge again. If a dictionary is lost, re-run that bundle into a new folder (the default when -OutputDirectory is not set), masked the same way as the other bundle, then run this merge again pointed at it." -f $Found, $C.Output)
        Test-Path -Path $C.Output | Should -BeFalse -Because 'no file may be written or zipped when masked and real rows could share one bundle'
    }

    It 'goes on to the one-dictionary stop once the masked gap''s dictionary is put back' {
        $C = New-Case
        $Token = 'prod_' + [guid]::NewGuid().ToString()
        New-Bundle -Dir $C.Gap -Base $script:GapBase -Inventory ([ordered]@{ Version = '3.2.3'; VirtualMachines = @((New-MaskedRecord $Token)) })
        New-Bundle -Dir $C.Recovery -Base $script:RecBase -Inventory ([ordered]@{ Version = '3.2.3'; AppServices = @((New-Record 'app01')) })
        { Merge-RecoveryData -GapBundlePath $C.Gap -RecoveryBundlePath $C.Recovery -OutputPath $C.Output -WarningAction SilentlyContinue } |
            Should -Throw -ExpectedMessage '*neither bundle has an ObfuscationDictionary*'

        $GapDict = [ordered]@{ GeneratedAt = '2026-01-01 00:00:00'; ResourceIdMap = [ordered]@{ $Token = '/id/gap' } }
        New-Bundle -Dir $C.Gap -Base $script:GapBase -Dictionary $GapDict
        { Merge-RecoveryData -GapBundlePath $C.Gap -RecoveryBundlePath $C.Recovery -OutputPath $C.Output -WarningAction SilentlyContinue } |
            Should -Throw -ExpectedMessage ('*recovery bundle ''{0}'' has no ObfuscationDictionary*' -f $C.Recovery)
        Test-Path -Path $C.Output | Should -BeFalse
    }

    It 'merges two plain bundles that hold a <What> really named like a token, and keeps its name' -ForEach @(
        @{ What = 'resource'; InGroup = $false }
        @{ What = 'resource in a group'; InGroup = $true }
    ) {
        $C = New-Case
        $Name = 'prod_' + [guid]::NewGuid().ToString()
        $Rg = if ($InGroup) { 'nonprod_' + [guid]::NewGuid().ToString() } else { 'rg-app' }
        New-Bundle -Dir $C.Gap -Base $script:GapBase -Inventory ([ordered]@{ Version = '3.2.3'; VirtualMachines = @((New-Record 'vm01'), (New-Record $Name -Rg $Rg)) })
        # A row without an id (an AVD user count, for one) holds no token.
        New-Bundle -Dir $C.Recovery -Base $script:RecBase -Inventory ([ordered]@{ Version = '3.2.3'; AppServices = @((New-Record $Name -Rg $Rg), (New-Record 'app01'), [ordered]@{ Name = 'no-id'; Total = 1 }) })

        $Result = Merge-RecoveryData -GapBundlePath $C.Gap -RecoveryBundlePath $C.Recovery -OutputPath $C.Output -WarningAction SilentlyContinue

        @($Result.Warnings).Count | Should -Be 0
        $Merged = Get-Content -Raw -LiteralPath $Result.OutputInventory | ConvertFrom-Json
        @($Merged.VirtualMachines.Name) | Should -Contain $Name
        @($Merged.AppServices.Name) | Should -Contain $Name
    }

    It 'stops when a row beside plain rows holds a token and <Case>' -ForEach @(
        @{ Case = 'has no id'; Row = { param($T) [ordered]@{ Name = $T; Location = 'eastus' } } }
        @{ Case = 'links to a masked id'; Row = { param($T) $R = New-Record 'nic01'; $R['VM'] = "/subscriptions/$T/resourcegroups/$T/providers/microsoft.compute/virtualmachines/$T"; $R } }
        @{ Case = 'has a masked name, group and subscription'; Row = { param($T) $R = New-Record $T -Rg $T; $R.Subscription = $T; $R } }
        @{ Case = 'has a masked name its id does not hold'; Row = { param($T) $R = New-Record 'vm02'; $R.Name = $T; $R } }
        @{ Case = 'more than half of the resources hold one'; Row = { param($T) (New-Record $T), (New-Record $T -Rg $T) } }
    ) {
        $C = New-Case
        New-Bundle -Dir $C.Gap -Base $script:GapBase -Inventory ([ordered]@{ Version = '3.2.3'; VirtualMachines = @((New-Record 'vm01')) + @(& $Row ('prod_' + [guid]::NewGuid().ToString())) })
        New-Bundle -Dir $C.Recovery -Base $script:RecBase -Inventory ([ordered]@{ Version = '3.2.3'; AppServices = @((New-Record 'app01')) })
        { Merge-RecoveryData -GapBundlePath $C.Gap -RecoveryBundlePath $C.Recovery -OutputPath $C.Output -WarningAction SilentlyContinue } |
            Should -Throw -ExpectedMessage '*neither bundle has an ObfuscationDictionary*'
        Test-Path -Path $C.Output | Should -BeFalse
    }

    It 'merges two plain bundles with no dictionary and no masked token' {
        $C = New-Case
        New-Bundle -Dir $C.Gap -Base $script:GapBase -Inventory ([ordered]@{ Version = '3.2.3'; VirtualMachines = @((New-Record 'vm01')) })
        New-Bundle -Dir $C.Recovery -Base $script:RecBase -Inventory ([ordered]@{ Version = '3.2.3'; AppServices = @((New-Record 'app01')) })

        $Result = Merge-RecoveryData -GapBundlePath $C.Gap -RecoveryBundlePath $C.Recovery -OutputPath $C.Output -WarningAction SilentlyContinue

        @($Result.Warnings).Count | Should -Be 0
        Test-Path -Path $Result.OutputZip | Should -BeTrue
    }

    It 'merges on the next run once the recovery is re-run without -Obfuscate into a new folder' {
        $C = New-Case
        $RecDict = [ordered]@{ GeneratedAt = '2026-01-02 00:00:00'; ResourceIdMap = [ordered]@{ 'prod_recTok' = '/id/rec' } }
        New-Bundle -Dir $C.Gap -Base $script:GapBase -Inventory ([ordered]@{ Version = '3.2.3'; VirtualMachines = @((New-Record 'vm01')) })
        New-Bundle -Dir $C.Recovery -Base $script:RecBase -Inventory ([ordered]@{ Version = '3.2.3'; AppServices = @((New-Record 'app01')) }) -Dictionary $RecDict
        { Merge-RecoveryData -GapBundlePath $C.Gap -RecoveryBundlePath $C.Recovery -OutputPath $C.Output -WarningAction SilentlyContinue } | Should -Throw

        # A re-run into the same folder would leave the old dictionary there and stop again; a new folder is the way out.
        $NewRecovery = $C.Recovery + '_rerun'
        New-Bundle -Dir $NewRecovery -Base $script:RecBase -Inventory ([ordered]@{ Version = '3.2.3'; AppServices = @((New-Record 'app01')) })
        $Result = Merge-RecoveryData -GapBundlePath $C.Gap -RecoveryBundlePath $NewRecovery -OutputPath $C.Output -WarningAction SilentlyContinue

        @($Result.Warnings).Count | Should -Be 0
        $Result.OutputDictionary | Should -BeNullOrEmpty
        Test-Path -Path $Result.OutputZip | Should -BeTrue
    }

    It 'does not stop or warn on token overlap when the gap ResourceIdMap is empty (<Case>)' -ForEach @(
        @{ Case = 'empty map'; GapIdMap = [ordered]@{} },
        @{ Case = 'no map'; GapIdMap = $null }
    ) {
        $C = New-Case
        # A masked run over a subscription with no resources writes an empty ResourceIdMap;
        # a seeded recovery that then finds resources shares no token with it, and no re-run can change that.
        $GapDict = [ordered]@{ GeneratedAt = '2026-01-01 00:00:00'; SubscriptionMap = [ordered]@{ 'prod_subtok' = 'Gap Sub' } }
        if ($null -ne $GapIdMap) { $GapDict['ResourceIdMap'] = $GapIdMap }
        $RecDict = [ordered]@{ GeneratedAt = '2026-01-02 00:00:00'; ResourceIdMap = [ordered]@{ 'prod_recNew' = '/id/new' }; SubscriptionMap = [ordered]@{ 'prod_subtok' = 'Gap Sub' } }
        New-Bundle -Dir $C.Gap -Base $script:GapBase -Inventory ([ordered]@{ Version = '3.2.3'; AppServices = @() }) -Dictionary $GapDict
        New-Bundle -Dir $C.Recovery -Base $script:RecBase -Inventory ([ordered]@{ Version = '3.2.3'; AppServices = @((New-Record 'app01')) }) -Dictionary $RecDict

        $Result = Merge-RecoveryData -GapBundlePath $C.Gap -RecoveryBundlePath $C.Recovery -OutputPath $C.Output -WarningAction SilentlyContinue

        ($Result.Warnings -join "`n") | Should -Not -Match 'share no ResourceIdMap token'
        Test-Path -Path $Result.OutputZip | Should -BeTrue
    }

    It 'gives no warning when a gap without resources holds only a subscription token, which a seeded run does not keep' {
        $C = New-Case
        $GapDict = [ordered]@{ GeneratedAt = '2026-01-01 00:00:00'; ResourceIdMap = [ordered]@{}; SubscriptionMap = [ordered]@{ 'prod_gapSub' = '/id/gap' }; SubscriptionNameMap = [ordered]@{ 'prod_gapSub' = 'Gap Sub' } }
        $RecDict = [ordered]@{ GeneratedAt = '2026-01-02 00:00:00'; ResourceIdMap = [ordered]@{ 'prod_recNew' = '/id/new' }; SubscriptionMap = [ordered]@{ 'prod_recSub' = '/id/new' }; SubscriptionNameMap = [ordered]@{ 'prod_recSub' = 'Gap Sub' } }
        New-Bundle -Dir $C.Gap -Base $script:GapBase -Inventory ([ordered]@{ Version = '3.2.3'; AppServices = @() }) -Dictionary $GapDict
        New-Bundle -Dir $C.Recovery -Base $script:RecBase -Inventory ([ordered]@{ Version = '3.2.3'; AppServices = @((New-Record 'app01')) }) -Dictionary $RecDict

        $Result = Merge-RecoveryData -GapBundlePath $C.Gap -RecoveryBundlePath $C.Recovery -OutputPath $C.Output -WarningAction SilentlyContinue

        @($Result.Warnings).Count | Should -Be 0
        Test-Path -Path $Result.OutputZip | Should -BeTrue
    }

    # No resource can carry two tokens then, so the merge goes on; a subscription or a tag value can.
    It 'warns and merges when the recovery was not seeded and <Case>' -ForEach @(
        @{ Case = 'the gap found no resources'; GapIds = [ordered]@{}; RecIds = [ordered]@{ 'prod_recNew' = '/id/new' } }
        @{ Case = 'the recovery found no resources'; GapIds = [ordered]@{ 'prod_gapTok' = '/id/gap' }; RecIds = [ordered]@{} }
    ) {
        $C = New-Case
        $GapDict = [ordered]@{ GeneratedAt = '2026-01-01 00:00:00'; ResourceIdMap = $GapIds; TagMap = [ordered]@{ 'prod_gapTag' = 'payments' } }
        $RecDict = [ordered]@{ GeneratedAt = '2026-01-02 00:00:00'; ResourceIdMap = $RecIds; TagMap = [ordered]@{ 'prod_recTag' = 'payments' } }
        New-Bundle -Dir $C.Gap -Base $script:GapBase -Inventory ([ordered]@{ Version = '3.2.3'; AppServices = @() }) -Dictionary $GapDict
        New-Bundle -Dir $C.Recovery -Base $script:RecBase -Inventory ([ordered]@{ Version = '3.2.3'; AppServices = @((New-Record 'app01')) }) -Dictionary $RecDict

        $Result = Merge-RecoveryData -GapBundlePath $C.Gap -RecoveryBundlePath $C.Recovery -OutputPath $C.Output -WarningAction SilentlyContinue

        @($Result.Warnings).Count | Should -Be 1
        $Result.Warnings[0] | Should -BeLike ("*share no masked token*probably not seeded with the gap dictionary*re-run the recovery with -Obfuscate -ObfuscationDictionary '{0}'*" -f (Join-Path $C.Gap ('ObfuscationDictionary_{0}.json' -f $script:GapBase)))
        Test-Path -Path $Result.OutputZip | Should -BeTrue
    }

    It 'merges with no warning when the recovery was seeded and <Case>' -ForEach @(
        @{ Case = 'the gap found no resources'; GapIds = [ordered]@{}; RecIds = [ordered]@{ 'prod_recNew' = '/id/new' }; GapTags = [ordered]@{ 'prod_gapTag' = 'payments' } }
        @{ Case = 'none of the ids of the gap was kept'; GapIds = [ordered]@{ 'prod_gapTok' = '/id/gap' }; RecIds = [ordered]@{}; GapTags = [ordered]@{ 'prod_gapTag' = 'payments' } }
        @{ Case = 'the gap holds no masked token at all'; GapIds = [ordered]@{}; RecIds = [ordered]@{ 'prod_recNew' = '/id/new' }; GapTags = [ordered]@{} }
    ) {
        $C = New-Case
        $RecTags = [ordered]@{ 'prod_recTag' = 'billing' }
        foreach ($Token in $GapTags.Keys) { $RecTags[$Token] = $GapTags[$Token] }
        $GapDict = [ordered]@{ GeneratedAt = '2026-01-01 00:00:00'; ResourceIdMap = $GapIds; TagMap = $GapTags }
        $RecDict = [ordered]@{ GeneratedAt = '2026-01-02 00:00:00'; ResourceIdMap = $RecIds; TagMap = $RecTags }
        New-Bundle -Dir $C.Gap -Base $script:GapBase -Inventory ([ordered]@{ Version = '3.2.3'; AppServices = @() }) -Dictionary $GapDict
        New-Bundle -Dir $C.Recovery -Base $script:RecBase -Inventory ([ordered]@{ Version = '3.2.3'; AppServices = @((New-Record 'app01')) }) -Dictionary $RecDict

        $Result = Merge-RecoveryData -GapBundlePath $C.Gap -RecoveryBundlePath $C.Recovery -OutputPath $C.Output -WarningAction SilentlyContinue

        @($Result.Warnings).Count | Should -Be 0
        Test-Path -Path $Result.OutputZip | Should -BeTrue
    }

    It 'leaves an existing output folder untouched when it stops' {
        $C = New-Case
        $GapDict = [ordered]@{ GeneratedAt = '2026-01-01 00:00:00'; ResourceIdMap = [ordered]@{ 'prod_gapTok' = '/id/gap' } }
        New-Bundle -Dir $C.Gap -Base $script:GapBase -Inventory ([ordered]@{ Version = '3.2.3'; VirtualMachines = @((New-Record 'vm01')) }) -Dictionary $GapDict
        New-Bundle -Dir $C.Recovery -Base $script:RecBase -Inventory ([ordered]@{ Version = '3.2.3'; AppServices = @((New-Record 'app01')) })
        New-Item -ItemType Directory -Path $C.Output -Force | Out-Null

        { Merge-RecoveryData -GapBundlePath $C.Gap -RecoveryBundlePath $C.Recovery -OutputPath $C.Output -WarningAction SilentlyContinue } |
            Should -Throw -ExpectedMessage '*has no ObfuscationDictionary*'
        @(Get-ChildItem -Path $C.Output -Force).Count | Should -Be 0 -Because 'no inventory, csv, metrics, html, dictionary or zip is written before the stop'
    }

    It 'merges cleanly on the next run once the recovery is re-run seeded with the gap dictionary' {
        $C = New-Case
        $GapDict = [ordered]@{ GeneratedAt = '2026-01-01 00:00:00'; ResourceIdMap = [ordered]@{ 'prod_gapTok' = '/id/gap' } }
        New-Bundle -Dir $C.Gap -Base $script:GapBase -Inventory ([ordered]@{ Version = '3.2.3'; VirtualMachines = @((New-Record 'vm01')) }) -Dictionary $GapDict
        New-Bundle -Dir $C.Recovery -Base $script:RecBase -Inventory ([ordered]@{ Version = '3.2.3'; AppServices = @((New-Record 'app01')) })
        { Merge-RecoveryData -GapBundlePath $C.Gap -RecoveryBundlePath $C.Recovery -OutputPath $C.Output -WarningAction SilentlyContinue } | Should -Throw

        # The way out: the seeded recovery re-run writes its dictionary, and the same merge command passes.
        $SeededDict = [ordered]@{ GeneratedAt = '2026-01-02 00:00:00'; ResourceIdMap = [ordered]@{ 'prod_gapTok' = '/id/gap'; 'prod_recNew' = '/id/new' } }
        New-Bundle -Dir $C.Recovery -Base $script:RecBase -Inventory ([ordered]@{ Version = '3.2.3'; AppServices = @((New-Record 'app01')) }) -Dictionary $SeededDict
        $Result = Merge-RecoveryData -GapBundlePath $C.Gap -RecoveryBundlePath $C.Recovery -OutputPath $C.Output -WarningAction SilentlyContinue

        @($Result.Warnings).Count | Should -Be 0
        Test-Path -Path $Result.OutputZip | Should -BeTrue
    }
}

Describe 'Merge-RecoveryData guards (advisory warnings)' {

    It 'merges with no warning when the dictionaries share ResourceIdMap tokens (seeded recovery)' {
        $C = New-Case
        $GapDict = [ordered]@{ GeneratedAt = '2026-01-01 00:00:00'; ResourceIdMap = [ordered]@{ 'prod_shared' = '/id/shared' } }
        $RecDict = [ordered]@{ GeneratedAt = '2026-01-02 00:00:00'; ResourceIdMap = [ordered]@{ 'prod_shared' = '/id/shared'; 'prod_recNew' = '/id/new' } }
        New-Bundle -Dir $C.Gap -Base $script:GapBase -Inventory ([ordered]@{ Version = '3.2.3'; VirtualMachines = @((New-Record 'vm01')) }) -Dictionary $GapDict
        New-Bundle -Dir $C.Recovery -Base $script:RecBase -Inventory ([ordered]@{ Version = '3.2.3'; AppServices = @((New-Record 'app01')) }) -Dictionary $RecDict

        $Result = Merge-RecoveryData -GapBundlePath $C.Gap -RecoveryBundlePath $C.Recovery -OutputPath $C.Output -WarningAction SilentlyContinue

        @($Result.Warnings).Count | Should -Be 0
        Test-Path -Path $Result.OutputZip | Should -BeTrue
    }

    It 'merges a gap whose dictionary kept the name $system with a recovery that masks it, and the merged dictionary maps both ids back' {
        $C = New-Case
        $P = '/subscriptions/prod_{0}/resourceGroups/prod_{1}/providers' -f [guid]::NewGuid(), [guid]::NewGuid()
        $Vm = '{0}/Microsoft.Compute/virtualMachines/prod_{1}' -f $P, [guid]::NewGuid()
        $Topics = '{0}/Microsoft.ServiceBus/namespaces/prod_{1}/topics' -f $P, [guid]::NewGuid()
        $OldId = $Topics + '/$system'
        $NewId = '{0}/prod_{1}' -f $Topics, [guid]::NewGuid()
        $RealId = '/subscriptions/{0}/resourceGroups/rg-app/providers/Microsoft.ServiceBus/namespaces/sb-a/topics/$system' -f $script:DocsGuid
        New-Bundle -Dir $C.Gap -Base $script:GapBase -Inventory ([ordered]@{ Version = '3.2.3'; VirtualMachines = @((New-Record 'vm01')) }) -Dictionary ([ordered]@{ GeneratedAt = '2026-01-01 00:00:00'; ResourceIdMap = [ordered]@{ $Vm = (New-Record 'vm01').ID; $OldId = $RealId } })
        New-Bundle -Dir $C.Recovery -Base $script:RecBase -Inventory ([ordered]@{ Version = '3.2.3'; AppServices = @((New-Record 'app01')) }) -Dictionary ([ordered]@{ GeneratedAt = '2026-01-02 00:00:00'; ResourceIdMap = [ordered]@{ $Vm = (New-Record 'vm01').ID; $NewId = $RealId } })

        $Result = Merge-RecoveryData -GapBundlePath $C.Gap -RecoveryBundlePath $C.Recovery -OutputPath $C.Output -WarningAction SilentlyContinue

        @($Result.Warnings).Count | Should -Be 0
        $Map = (Get-Content -Raw -LiteralPath $Result.OutputDictionary | ConvertFrom-Json).ResourceIdMap
        $Map.$OldId | Should -BeExactly $RealId
        $Map.$NewId | Should -BeExactly $RealId
    }

    It 'warns when a replaced inventory key has fewer records than the gap held' {
        $C = New-Case
        New-Bundle -Dir $C.Gap -Base $script:GapBase -Inventory ([ordered]@{ Version = '3.2.3'; VirtualMachines = @((New-Record 'vm01'), (New-Record 'vm02')) })
        New-Bundle -Dir $C.Recovery -Base $script:RecBase -Inventory ([ordered]@{ Version = '3.2.3'; VirtualMachines = @((New-Record 'vm-only-one')) })

        $Result = Merge-RecoveryData -GapBundlePath $C.Gap -RecoveryBundlePath $C.Recovery -OutputPath $C.Output -WarningAction SilentlyContinue

        ($Result.Warnings -join "`n") | Should -Match 'REPLACED with FEWER records'
    }

    It 'warns when -RecoverConsumption replaces with fewer rows than the gap CSV' {
        $C = New-Case
        $GapCsv = "$script:CsvHeader`n{},Compute,m1,GAP1,eastus,vm,1,Hours,2026-01-01,2026-01-02,/id,eastus,,,`n{},Compute,m2,GAP2,eastus,vm,1,Hours,2026-01-01,2026-01-02,/id,eastus,,,"
        $RecCsv = "$script:CsvHeader`n{},Compute,m1,REC1,eastus,vm,1,Hours,2026-01-01,2026-01-02,/id,eastus,,,"
        New-Bundle -Dir $C.Gap -Base $script:GapBase -Inventory ([ordered]@{ Version = '3.2.3'; VirtualMachines = @((New-Record 'vm01')) }) -ConsumptionCsv $GapCsv
        New-Bundle -Dir $C.Recovery -Base $script:RecBase -Inventory ([ordered]@{ Version = '3.2.3'; VirtualMachines = @((New-Record 'vm01')) }) -ConsumptionCsv $RecCsv

        $Result = Merge-RecoveryData -GapBundlePath $C.Gap -RecoveryBundlePath $C.Recovery -OutputPath $C.Output -RecoverConsumption -WarningAction SilentlyContinue

        ($Result.Warnings -join "`n") | Should -Match 'FEWER rows than the gap CSV'
    }

    It 'warns when -RecoverConsumption billing window differs from the gap CSV' {
        $C = New-Case
        $GapCsv = "$script:CsvHeader`n{},Compute,m1,GAP1,eastus,vm,1,Hours,2026-01-01,2026-01-02,/id,eastus,,,"
        $RecCsv = "$script:CsvHeader`n{},Compute,m1,REC1,eastus,vm,1,Hours,2026-02-01,2026-02-02,/id,eastus,,,"
        New-Bundle -Dir $C.Gap -Base $script:GapBase -Inventory ([ordered]@{ Version = '3.2.3'; VirtualMachines = @((New-Record 'vm01')) }) -ConsumptionCsv $GapCsv
        New-Bundle -Dir $C.Recovery -Base $script:RecBase -Inventory ([ordered]@{ Version = '3.2.3'; VirtualMachines = @((New-Record 'vm01')) }) -ConsumptionCsv $RecCsv

        $Result = Merge-RecoveryData -GapBundlePath $C.Gap -RecoveryBundlePath $C.Recovery -OutputPath $C.Output -RecoverConsumption -WarningAction SilentlyContinue

        ($Result.Warnings -join "`n") | Should -Match 'billing window differs'
    }

    It 'warns when -RecoverConsumption billing window moved two days across a year end, with the same row count' {
        $C = New-Case
        function Get-TestDayLine { param([datetime]$From) [string]::Join("`n", [string[]]@(0..29 | ForEach-Object { '{},Compute,m' + $_ + ',X,eastus,vm,1,Hours,"' + $From.AddDays($_).ToString('M/d/yyyy h:mm:ss tt', [System.Globalization.CultureInfo]::InvariantCulture) + '","' + $From.AddDays($_ + 1).ToString('M/d/yyyy h:mm:ss tt', [System.Globalization.CultureInfo]::InvariantCulture) + '",/id,eastus,,,' })) }
        $GapCsv = "$script:CsvHeader`n" + (Get-TestDayLine ([datetime]'2025-12-15'))
        $RecCsv = "$script:CsvHeader`n" + (Get-TestDayLine ([datetime]'2025-12-17'))
        New-Bundle -Dir $C.Gap -Base $script:GapBase -Inventory ([ordered]@{ Version = '3.2.3'; VirtualMachines = @((New-Record 'vm01')) }) -ConsumptionCsv $GapCsv
        New-Bundle -Dir $C.Recovery -Base $script:RecBase -Inventory ([ordered]@{ Version = '3.2.3'; VirtualMachines = @((New-Record 'vm01')) }) -ConsumptionCsv $RecCsv

        $Result = Merge-RecoveryData -GapBundlePath $C.Gap -RecoveryBundlePath $C.Recovery -OutputPath $C.Output -RecoverConsumption -WarningAction SilentlyContinue

        @($Result.Warnings | Where-Object { [regex]::IsMatch([string]$_, 'billing window differs', [System.Text.RegularExpressions.RegexOptions]'IgnoreCase, CultureInvariant') }).Count | Should -BeGreaterThan 0
        @($Result.Warnings | Where-Object { [regex]::IsMatch([string]$_, 'gap: 12/15/2025 12:00:00 AM\.\.1/14/2026 12:00:00 AM; recovery: 12/17/2025 12:00:00 AM\.\.1/16/2026 12:00:00 AM', [System.Text.RegularExpressions.RegexOptions]'IgnoreCase, CultureInvariant') }).Count | Should -BeGreaterThan 0
    }

    It 'warns that the times differ, not that the window moved, when the endpoints are the same and a middle day is missing' {
        $C = New-Case
        function Get-TestDayLine { param([int[]]$Offsets) [string]::Join("`n", [string[]]@($Offsets | ForEach-Object { '{},Compute,m' + $_ + ',X,eastus,vm,1,Hours,"' + ([datetime]'2026-03-01').AddDays($_).ToString('M/d/yyyy h:mm:ss tt', [System.Globalization.CultureInfo]::InvariantCulture) + '","' + ([datetime]'2026-03-01').AddDays($_ + 1).ToString('M/d/yyyy h:mm:ss tt', [System.Globalization.CultureInfo]::InvariantCulture) + '",/id,eastus,,,' })) }
        $GapCsv = "$script:CsvHeader`n" + (Get-TestDayLine (0..9))
        $RecCsv = "$script:CsvHeader`n" + (Get-TestDayLine (@(0..4) + @(6..9)))
        New-Bundle -Dir $C.Gap -Base $script:GapBase -Inventory ([ordered]@{ Version = '3.2.3'; VirtualMachines = @((New-Record 'vm01')) }) -ConsumptionCsv $GapCsv
        New-Bundle -Dir $C.Recovery -Base $script:RecBase -Inventory ([ordered]@{ Version = '3.2.3'; VirtualMachines = @((New-Record 'vm01')) }) -ConsumptionCsv $RecCsv

        $Result = Merge-RecoveryData -GapBundlePath $C.Gap -RecoveryBundlePath $C.Recovery -OutputPath $C.Output -RecoverConsumption -WarningAction SilentlyContinue

        @($Result.Warnings | Where-Object { [regex]::IsMatch([string]$_, '0 start and 0 end time\(s\) only in the recovery CSV, 1 start and 1 end time\(s\) only in the gap CSV', [System.Text.RegularExpressions.RegexOptions]'IgnoreCase, CultureInvariant') }).Count | Should -BeGreaterThan 0
        @($Result.Warnings | Where-Object { [regex]::IsMatch([string]$_, 'billing window differs', [System.Text.RegularExpressions.RegexOptions]'IgnoreCase, CultureInvariant') }).Count | Should -Be 0
    }

    It 'compares only the endpoints when a file holds more distinct times than are kept: <Case>' -ForEach @(
        @{ Case = 'same endpoints'; RecEnd = 10; Moved = $false }
        @{ Case = 'the end moved'; RecEnd = 11; Moved = $true }
    ) {
        $C = New-Case
        $Csv = "$script:CsvHeader`n{},Compute,m1,G1,eastus,vm,1,Hours,2026-03-01,2026-03-02,/id,eastus,,,"
        New-Bundle -Dir $C.Gap -Base $script:GapBase -Inventory ([ordered]@{ Version = '3.2.3'; VirtualMachines = @((New-Record 'vm01')) }) -ConsumptionCsv $Csv
        New-Bundle -Dir $C.Recovery -Base $script:RecBase -Inventory ([ordered]@{ Version = '3.2.3'; VirtualMachines = @((New-Record 'vm01')) }) -ConsumptionCsv $Csv
        # The summaries of two files whose kept times differ (a capped side keeps only some):
        # the merge reads the gap CSV first, then the recovery CSV.
        $script:CapEnd = $RecEnd
        $script:CapCalls = 0
        Mock Get-RdaConsumptionCsvSummary {
            $Day = [datetime]::new(2026, 3, 1, 0, 0, 0, [System.DateTimeKind]::Utc)
            $script:CapCalls++
            $Gap = ($script:CapCalls -eq 1)
            $End = if ($Gap) { 10 } else { $script:CapEnd }
            [pscustomobject]@{ RowCount = 20000; StartTimes = @($Day.Ticks, $Day.AddDays($(if ($Gap) { 1 } else { 2 })).Ticks); EndTimes = @($Day.AddDays($End).Ticks); MinStart = 's'; MaxEnd = 'e' + $End; MinStartDate = $Day; MaxEndDate = $Day.AddDays($End); UnreadTimes = 0; TimesCapped = (-not $Gap); TimeCap = 10000 }
        }
        $Result = Merge-RecoveryData -GapBundlePath $C.Gap -RecoveryBundlePath $C.Recovery -OutputPath $C.Output -RecoverConsumption -WarningAction SilentlyContinue
        @($Result.Warnings | Where-Object { [regex]::IsMatch([string]$_, 'more than 10000 distinct start times, or more than 10000 distinct end times; only the first start and the last end', [System.Text.RegularExpressions.RegexOptions]'IgnoreCase, CultureInvariant') }).Count | Should -Be 1
        @($Result.Warnings | Where-Object { [regex]::IsMatch([string]$_, 'but not the same start and end times', [System.Text.RegularExpressions.RegexOptions]'IgnoreCase, CultureInvariant') }).Count | Should -Be 0 -Because 'the kept times of a capped file are not all its times'
        @($Result.Warnings | Where-Object { [regex]::IsMatch([string]$_, 'billing window differs', [System.Text.RegularExpressions.RegexOptions]'IgnoreCase, CultureInvariant') }).Count | Should -Be ([int]$Moved)
    }

    It 'counts the times in one file only quickly when both files hold the cap of times' {
        $C = New-Case
        $Csv = "$script:CsvHeader`n{},Compute,m1,G1,eastus,vm,1,Hours,2026-03-01,2026-03-02,/id,eastus,,,"
        New-Bundle -Dir $C.Gap -Base $script:GapBase -Inventory ([ordered]@{ Version = '3.2.3'; VirtualMachines = @((New-Record 'vm01')) }) -ConsumptionCsv $Csv
        New-Bundle -Dir $C.Recovery -Base $script:RecBase -Inventory ([ordered]@{ Version = '3.2.3'; VirtualMachines = @((New-Record 'vm01')) }) -ConsumptionCsv $Csv
        # Two uncapped summaries of 10000 times each with the same endpoints: only the first
        # and the last time are shared (gap first, then recovery).
        $script:CapCalls = 0
        Mock Get-RdaConsumptionCsvSummary {
            $script:CapCalls++
            $Day = [datetime]::new(2026, 3, 1, 0, 0, 0, [System.DateTimeKind]::Utc)
            $Odd = [long]($script:CapCalls - 1)
            $Times = [long[]]@(0) + [long[]]@(1..9998 | ForEach-Object { [long]$_ * 2 + $Odd }) + [long[]]@(1000000)
            $Ticks = [long[]]@($Times | ForEach-Object { $Day.Ticks + $_ })
            [pscustomobject]@{ RowCount = 10000; StartTimes = $Ticks; EndTimes = $Ticks; MinStart = 's'; MaxEnd = 'e'; MinStartDate = $Day; MaxEndDate = $Day.AddTicks(1000000); UnreadTimes = 0; TimesCapped = $false; TimeCap = 10000 }
        }
        $Took = Measure-Command { $script:CapResult = Merge-RecoveryData -GapBundlePath $C.Gap -RecoveryBundlePath $C.Recovery -OutputPath $C.Output -RecoverConsumption -WarningAction SilentlyContinue }
        @($script:CapResult.Warnings | Where-Object { [regex]::IsMatch([string]$_, '9998 start and 9998 end time\(s\) only in the recovery CSV, 9998 start and 9998 end time\(s\) only in the gap CSV', [System.Text.RegularExpressions.RegexOptions]'IgnoreCase, CultureInvariant') }).Count | Should -Be 1
        # A list search per time took about 8 seconds for two of the four counts.
        $Took.TotalSeconds | Should -BeLessThan 4
    }

    It 'gives no capped warning when the other window cannot be told, only that the windows were not compared' {
        $C = New-Case
        $Csv = "$script:CsvHeader`n{},Compute,m1,G1,eastus,vm,1,Hours,2026-03-01,2026-03-02,/id,eastus,,,"
        New-Bundle -Dir $C.Gap -Base $script:GapBase -Inventory ([ordered]@{ Version = '3.2.3'; VirtualMachines = @((New-Record 'vm01')) }) -ConsumptionCsv $Csv
        New-Bundle -Dir $C.Recovery -Base $script:RecBase -Inventory ([ordered]@{ Version = '3.2.3'; VirtualMachines = @((New-Record 'vm01')) }) -ConsumptionCsv $Csv
        # The gap file is capped; in the recovery file no end time reads (gap first, then recovery).
        $script:CapCalls = 0
        Mock Get-RdaConsumptionCsvSummary {
            $Day = [datetime]::new(2026, 3, 1, 0, 0, 0, [System.DateTimeKind]::Utc)
            $script:CapCalls++
            if ($script:CapCalls -eq 1) { [pscustomobject]@{ RowCount = 20000; StartTimes = @($Day.Ticks); EndTimes = @($Day.AddDays(1).Ticks); MinStart = 's'; MaxEnd = 'e'; MinStartDate = $Day; MaxEndDate = $Day.AddDays(1); UnreadTimes = 0; TimesCapped = $true; TimeCap = 10000 } }
            else { [pscustomobject]@{ RowCount = 20000; StartTimes = @($Day.Ticks); EndTimes = @(); MinStart = 's'; MaxEnd = $null; MinStartDate = $Day; MaxEndDate = $null; UnreadTimes = 20000; TimesCapped = $false; TimeCap = 10000 } }
        }
        $Result = Merge-RecoveryData -GapBundlePath $C.Gap -RecoveryBundlePath $C.Recovery -OutputPath $C.Output -RecoverConsumption -WarningAction SilentlyContinue
        @($Result.Warnings | Where-Object { [regex]::IsMatch([string]$_, 'could not be told', [System.Text.RegularExpressions.RegexOptions]'IgnoreCase, CultureInvariant') }).Count | Should -Be 1
        @($Result.Warnings | Where-Object { [regex]::IsMatch([string]$_, 'only the first start and the last end', [System.Text.RegularExpressions.RegexOptions]'IgnoreCase, CultureInvariant') }).Count | Should -Be 0 -Because 'nothing was compared'
    }

    It 'names an end time that differs when the starts and the window are the same' {
        $C = New-Case
        $GapCsv = "$script:CsvHeader`n{},Compute,m1,G1,eastus,vm,1,Hours,2026-01-01,2026-01-02,/id,eastus,,,`n{},Compute,m2,G2,eastus,vm,1,Hours,2026-01-02,2026-01-03,/id,eastus,,,`n{},Compute,m3,G3,eastus,vm,1,Hours,2026-01-03,2026-01-04,/id,eastus,,,"
        $RecCsv = "$script:CsvHeader`n{},Compute,m1,R1,eastus,vm,1,Hours,2026-01-01,2026-01-02,/id,eastus,,,`n{},Compute,m2,R2,eastus,vm,1,Hours,2026-01-02,2026-01-02T12:00:00,/id,eastus,,,`n{},Compute,m3,R3,eastus,vm,1,Hours,2026-01-03,2026-01-04,/id,eastus,,,"
        New-Bundle -Dir $C.Gap -Base $script:GapBase -Inventory ([ordered]@{ Version = '3.2.3'; VirtualMachines = @((New-Record 'vm01')) }) -ConsumptionCsv $GapCsv
        New-Bundle -Dir $C.Recovery -Base $script:RecBase -Inventory ([ordered]@{ Version = '3.2.3'; VirtualMachines = @((New-Record 'vm01')) }) -ConsumptionCsv $RecCsv

        $Result = Merge-RecoveryData -GapBundlePath $C.Gap -RecoveryBundlePath $C.Recovery -OutputPath $C.Output -RecoverConsumption -WarningAction SilentlyContinue

        @($Result.Warnings | Where-Object { [regex]::IsMatch([string]$_, '0 start and 1 end time\(s\) only in the recovery CSV, 0 start and 1 end time\(s\) only in the gap CSV', [System.Text.RegularExpressions.RegexOptions]'IgnoreCase, CultureInvariant') }).Count | Should -BeGreaterThan 0
    }

    It 'warns when the recovery billing window moved one day across a month end, with the same row count' {
        $C = New-Case
        function Get-TestDayLine { param([datetime]$From) [string]::Join("`n", [string[]]@(0..29 | ForEach-Object { '{},Compute,m' + $_ + ',X,eastus,vm,1,Hours,"' + $From.AddDays($_).ToString('M/d/yyyy h:mm:ss tt', [System.Globalization.CultureInfo]::InvariantCulture) + '","' + $From.AddDays($_ + 1).ToString('M/d/yyyy h:mm:ss tt', [System.Globalization.CultureInfo]::InvariantCulture) + '",/id,eastus,,,' })) }
        New-Bundle -Dir $C.Gap -Base $script:GapBase -Inventory ([ordered]@{ Version = '3.2.3'; VirtualMachines = @((New-Record 'vm01')) }) -ConsumptionCsv ("$script:CsvHeader`n" + (Get-TestDayLine ([datetime]'2026-09-01')))
        New-Bundle -Dir $C.Recovery -Base $script:RecBase -Inventory ([ordered]@{ Version = '3.2.3'; VirtualMachines = @((New-Record 'vm01')) }) -ConsumptionCsv ("$script:CsvHeader`n" + (Get-TestDayLine ([datetime]'2026-09-02')))
        $Result = Merge-RecoveryData -GapBundlePath $C.Gap -RecoveryBundlePath $C.Recovery -OutputPath $C.Output -RecoverConsumption -WarningAction SilentlyContinue
        @($Result.Warnings | Where-Object { [regex]::IsMatch([string]$_, 'gap: 9/1/2026 12:00:00 AM\.\.10/1/2026 12:00:00 AM; recovery: 9/2/2026 12:00:00 AM\.\.10/2/2026 12:00:00 AM', [System.Text.RegularExpressions.RegexOptions]'IgnoreCase, CultureInvariant') }).Count | Should -BeGreaterThan 0
    }

    It 'says the window cannot be told when no end time reads, never that the windows are the same' {
        $C = New-Case
        $GapCsv = "$script:CsvHeader`n{},Compute,m1,G1,eastus,vm,1,Hours,2026-01-01,bad-gap,/id,eastus,,,"
        $RecCsv = "$script:CsvHeader`n{},Compute,m1,R1,eastus,vm,1,Hours,2026-01-01,bad-recovery,/id,eastus,,,"
        New-Bundle -Dir $C.Gap -Base $script:GapBase -Inventory ([ordered]@{ Version = '3.2.3'; VirtualMachines = @((New-Record 'vm01')) }) -ConsumptionCsv $GapCsv
        New-Bundle -Dir $C.Recovery -Base $script:RecBase -Inventory ([ordered]@{ Version = '3.2.3'; VirtualMachines = @((New-Record 'vm01')) }) -ConsumptionCsv $RecCsv
        $Result = Merge-RecoveryData -GapBundlePath $C.Gap -RecoveryBundlePath $C.Recovery -OutputPath $C.Output -RecoverConsumption -WarningAction SilentlyContinue
        @($Result.Warnings | Where-Object { [regex]::IsMatch([string]$_, 'could not be told', [System.Text.RegularExpressions.RegexOptions]'IgnoreCase, CultureInvariant') }).Count | Should -BeGreaterThan 0
        @($Result.Warnings | Where-Object { [regex]::IsMatch([string]$_, 'same billing window', [System.Text.RegularExpressions.RegexOptions]'IgnoreCase, CultureInvariant') }).Count | Should -Be 0
    }

    It 'reads one time written two ways as the same time in the two files' {
        $C = New-Case
        $GapCsv = "$script:CsvHeader`n{},Compute,m1,G1,eastus,vm,1,Hours,1/1/2026 12:00:00 AM,1/2/2026 12:00:00 AM,/id,eastus,,,"
        $RecCsv = "$script:CsvHeader`n{},Compute,m1,R1,eastus,vm,1,Hours,2026-01-01,2026-01-02,/id,eastus,,,"
        New-Bundle -Dir $C.Gap -Base $script:GapBase -Inventory ([ordered]@{ Version = '3.2.3'; VirtualMachines = @((New-Record 'vm01')) }) -ConsumptionCsv $GapCsv
        New-Bundle -Dir $C.Recovery -Base $script:RecBase -Inventory ([ordered]@{ Version = '3.2.3'; VirtualMachines = @((New-Record 'vm01')) }) -ConsumptionCsv $RecCsv
        $Result = Merge-RecoveryData -GapBundlePath $C.Gap -RecoveryBundlePath $C.Recovery -OutputPath $C.Output -RecoverConsumption -WarningAction SilentlyContinue
        @($Result.Warnings | Where-Object { [regex]::IsMatch([string]$_, 'billing window', [System.Text.RegularExpressions.RegexOptions]'IgnoreCase, CultureInvariant') }).Count | Should -Be 0
    }

    It 'does not say gap rows are dropped when only the recovery holds an extra day' {
        $C = New-Case
        function Get-TestDayLine { param([int[]]$Offsets) [string]::Join("`n", [string[]]@($Offsets | ForEach-Object { '{},Compute,m' + $_ + ',X,eastus,vm,1,Hours,"' + ([datetime]'2026-03-01').AddDays($_).ToString('M/d/yyyy h:mm:ss tt', [System.Globalization.CultureInfo]::InvariantCulture) + '","' + ([datetime]'2026-03-01').AddDays($_ + 1).ToString('M/d/yyyy h:mm:ss tt', [System.Globalization.CultureInfo]::InvariantCulture) + '",/id,eastus,,,' })) }
        New-Bundle -Dir $C.Gap -Base $script:GapBase -Inventory ([ordered]@{ Version = '3.2.3'; VirtualMachines = @((New-Record 'vm01')) }) -ConsumptionCsv ("$script:CsvHeader`n" + (Get-TestDayLine (@(0..4) + @(6..9))))
        New-Bundle -Dir $C.Recovery -Base $script:RecBase -Inventory ([ordered]@{ Version = '3.2.3'; VirtualMachines = @((New-Record 'vm01')) }) -ConsumptionCsv ("$script:CsvHeader`n" + (Get-TestDayLine (0..9)))
        $Result = Merge-RecoveryData -GapBundlePath $C.Gap -RecoveryBundlePath $C.Recovery -OutputPath $C.Output -RecoverConsumption -WarningAction SilentlyContinue
        @($Result.Warnings | Where-Object { [regex]::IsMatch([string]$_, '1 start and 1 end time\(s\) only in the recovery CSV, 0 start and 0 end time\(s\) only in the gap CSV\.', [System.Text.RegularExpressions.RegexOptions]'IgnoreCase, CultureInvariant') }).Count | Should -BeGreaterThan 0
        @($Result.Warnings | Where-Object { [regex]::IsMatch([string]$_, 'are dropped', [System.Text.RegularExpressions.RegexOptions]'IgnoreCase, CultureInvariant') }).Count | Should -Be 0
    }

    It 'warns about recovery times that do not read as a date, and still compares the rest' {
        $C = New-Case
        $GapCsv = "$script:CsvHeader`n{},Compute,m1,G1,eastus,vm,1,Hours,2026-01-01,2026-01-02,/id,eastus,,,`n{},Compute,m3,G3,eastus,vm,1,Hours,2026-01-03,2026-01-04,/id,eastus,,,"
        $RecCsv = "$script:CsvHeader`n{},Compute,m1,R1,eastus,vm,1,Hours,2026-01-01,2026-01-02,/id,eastus,,,`n{},Compute,m2,R2,eastus,vm,1,Hours,soon,2026-01-02,/id,eastus,,,`n{},Compute,m4,R4,eastus,vm,1,Hours,2026-01-02,2026-01-03,/id,eastus,,,`n{},Compute,m3,R3,eastus,vm,1,Hours,2026-01-03,2026-01-04,/id,eastus,,,"
        New-Bundle -Dir $C.Gap -Base $script:GapBase -Inventory ([ordered]@{ Version = '3.2.3'; VirtualMachines = @((New-Record 'vm01')) }) -ConsumptionCsv $GapCsv
        New-Bundle -Dir $C.Recovery -Base $script:RecBase -Inventory ([ordered]@{ Version = '3.2.3'; VirtualMachines = @((New-Record 'vm01')) }) -ConsumptionCsv $RecCsv
        $Result = Merge-RecoveryData -GapBundlePath $C.Gap -RecoveryBundlePath $C.Recovery -OutputPath $C.Output -RecoverConsumption -WarningAction SilentlyContinue
        @($Result.Warnings | Where-Object { [regex]::IsMatch([string]$_, 'the recovery consumption CSV has 1 start or end time\(s\) that do not read as a date', [System.Text.RegularExpressions.RegexOptions]'IgnoreCase, CultureInvariant') }).Count | Should -BeGreaterThan 0
        @($Result.Warnings | Where-Object { [regex]::IsMatch([string]$_, '1 start and 1 end time\(s\) only in the recovery CSV, 0 start and 0 end time\(s\) only in the gap CSV', [System.Text.RegularExpressions.RegexOptions]'IgnoreCase, CultureInvariant') }).Count | Should -BeGreaterThan 0 -Because 'the times that read are still compared'
        @($Result.Warnings | Where-Object { [regex]::IsMatch([string]$_, 'soon', [System.Text.RegularExpressions.RegexOptions]'IgnoreCase, CultureInvariant') }).Count | Should -Be 0 -Because 'an unread time is no endpoint'
    }

    It 'warns about an empty start time among times that read' {
        $C = New-Case
        $GapCsv = "$script:CsvHeader`n{},Compute,m1,G1,eastus,vm,1,Hours,2026-01-01,2026-01-02,/id,eastus,,,"
        $RecCsv = "$script:CsvHeader`n{},Compute,m1,R1,eastus,vm,1,Hours,2026-01-01,2026-01-02,/id,eastus,,,`n{},Compute,m2,R2,eastus,vm,1,Hours,,2026-01-02,/id,eastus,,,"
        New-Bundle -Dir $C.Gap -Base $script:GapBase -Inventory ([ordered]@{ Version = '3.2.3'; VirtualMachines = @((New-Record 'vm01')) }) -ConsumptionCsv $GapCsv
        New-Bundle -Dir $C.Recovery -Base $script:RecBase -Inventory ([ordered]@{ Version = '3.2.3'; VirtualMachines = @((New-Record 'vm01')) }) -ConsumptionCsv $RecCsv
        $Result = Merge-RecoveryData -GapBundlePath $C.Gap -RecoveryBundlePath $C.Recovery -OutputPath $C.Output -RecoverConsumption -WarningAction SilentlyContinue
        @($Result.Warnings | Where-Object { [regex]::IsMatch([string]$_, 'the recovery consumption CSV has 1 start or end time\(s\) that do not read as a date', [System.Text.RegularExpressions.RegexOptions]'IgnoreCase, CultureInvariant') }).Count | Should -BeGreaterThan 0
    }

    It 'emits the HTML-does-not-render-metrics advisory under -RecoverMetrics' {
        $C = New-Case
        New-Bundle -Dir $C.Gap -Base $script:GapBase -Inventory ([ordered]@{ Version = '3.2.3'; VirtualMachines = @((New-Record 'vm01')) }) -MetricsFiles @{ '__0' = '{"Metrics":["gap-metric"]}' }
        New-Bundle -Dir $C.Recovery -Base $script:RecBase -Inventory ([ordered]@{ Version = '3.2.3'; VirtualMachines = @((New-Record 'vm01')) }) -MetricsFiles @{ '__0' = '{"Metrics":["rec-metric"]}' }

        $Result = Merge-RecoveryData -GapBundlePath $C.Gap -RecoveryBundlePath $C.Recovery -OutputPath $C.Output -RecoverMetrics -WarningAction SilentlyContinue

        ($Result.Warnings -join "`n") | Should -Match 'does not render metrics'
    }

    It 'HARD FAILS when the gap dictionary does not match its inventory (wrong dictionary)' {
        $C = New-Case
        $GapInv = [ordered]@{
            Version         = '3.2.3'
            VirtualMachines = @(
                [ordered]@{ Name = 'vm01'; ID = 'prod_11111111-1111-1111-1111-111111111111' },
                [ordered]@{ Name = 'vm02'; ID = 'prod_22222222-2222-2222-2222-222222222222' },
                [ordered]@{ Name = 'vm03'; ID = 'prod_33333333-3333-3333-3333-333333333333' }
            )
        }
        # Dictionary from a DIFFERENT run: none of the gap inventory's tokens appear.
        $WrongDict = [ordered]@{ GeneratedAt = '2026-01-01 00:00:00'; ResourceIdMap = [ordered]@{ 'prod_99999999-9999-9999-9999-999999999999' = '/id/x' } }
        New-Bundle -Dir $C.Gap -Base $script:GapBase -Inventory $GapInv -Dictionary $WrongDict
        # The recovery carries the same dictionary (seeded from it), so only the gap's wrong dictionary is at fault.
        New-Bundle -Dir $C.Recovery -Base $script:RecBase -Inventory ([ordered]@{ Version = '3.2.3'; AppServices = @((New-Record 'app01')) }) -Dictionary $WrongDict

        { Merge-RecoveryData -GapBundlePath $C.Gap -RecoveryBundlePath $C.Recovery -OutputPath $C.Output -WarningAction SilentlyContinue } |
            Should -Throw -ExpectedMessage '*does NOT match its inventory*'
    }

    It 'HARD FAILS when the recovery dictionary does not match its inventory' {
        $C = New-Case
        $RecInv = [ordered]@{
            Version         = '3.2.3'
            VirtualMachines = @(
                [ordered]@{ Name = 'vm01'; ID = 'prod_aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa' },
                [ordered]@{ Name = 'vm02'; ID = 'prod_bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb' },
                [ordered]@{ Name = 'vm03'; ID = 'prod_cccccccc-cccc-cccc-cccc-cccccccccccc' }
            )
        }
        $WrongDict = [ordered]@{ GeneratedAt = '2026-01-02 00:00:00'; ResourceIdMap = [ordered]@{ 'prod_dddddddd-dddd-dddd-dddd-dddddddddddd' = '/id/y' } }
        # The gap carries the same dictionary, so only the recovery's wrong dictionary is at fault.
        New-Bundle -Dir $C.Gap -Base $script:GapBase -Inventory ([ordered]@{ Version = '3.2.3'; AppServices = @((New-Record 'app01')) }) -Dictionary $WrongDict
        New-Bundle -Dir $C.Recovery -Base $script:RecBase -Inventory $RecInv -Dictionary $WrongDict

        { Merge-RecoveryData -GapBundlePath $C.Gap -RecoveryBundlePath $C.Recovery -OutputPath $C.Output -WarningAction SilentlyContinue } |
            Should -Throw -ExpectedMessage '*recovery bundle*does NOT match its inventory*'
    }

    It 'passes when the dictionary contains all of its inventory tokens (correct dictionary)' {
        $C = New-Case
        $GapInv = [ordered]@{
            Version         = '3.2.3'
            VirtualMachines = @(
                [ordered]@{ Name = 'vm01'; ID = 'prod_11111111-1111-1111-1111-111111111111' },
                [ordered]@{ Name = 'vm02'; ID = 'prod_22222222-2222-2222-2222-222222222222' },
                [ordered]@{ Name = 'vm03'; ID = 'prod_33333333-3333-3333-3333-333333333333' }
            )
        }
        $GoodDict = [ordered]@{
            GeneratedAt   = '2026-01-01 00:00:00'
            ResourceIdMap = [ordered]@{
                'prod_11111111-1111-1111-1111-111111111111' = '/id/1'
                'prod_22222222-2222-2222-2222-222222222222' = '/id/2'
                'prod_33333333-3333-3333-3333-333333333333' = '/id/3'
            }
        }
        New-Bundle -Dir $C.Gap -Base $script:GapBase -Inventory $GapInv -Dictionary $GoodDict
        New-Bundle -Dir $C.Recovery -Base $script:RecBase -Inventory ([ordered]@{ Version = '3.2.3'; AppServices = @((New-Record 'app01')) }) -Dictionary $GoodDict

        { Merge-RecoveryData -GapBundlePath $C.Gap -RecoveryBundlePath $C.Recovery -OutputPath $C.Output -WarningAction SilentlyContinue } |
            Should -Not -Throw
    }

    It 'warns (does not fail) on partial dictionary coverage below 50 percent' {
        $C = New-Case
        $GapInv = [ordered]@{
            Version         = '3.2.3'
            VirtualMachines = @(
                [ordered]@{ Name = 'vm01'; ID = 'prod_11111111-1111-1111-1111-111111111111' },
                [ordered]@{ Name = 'vm02'; ID = 'prod_22222222-2222-2222-2222-222222222222' },
                [ordered]@{ Name = 'vm03'; ID = 'prod_33333333-3333-3333-3333-333333333333' },
                [ordered]@{ Name = 'vm04'; ID = 'prod_44444444-4444-4444-4444-444444444444' }
            )
        }
        # Only 1 of 4 tokens present -> 25% coverage -> warn, not throw.
        $PartialDict = [ordered]@{ GeneratedAt = '2026-01-01 00:00:00'; ResourceIdMap = [ordered]@{ 'prod_11111111-1111-1111-1111-111111111111' = '/id/1' } }
        New-Bundle -Dir $C.Gap -Base $script:GapBase -Inventory $GapInv -Dictionary $PartialDict
        New-Bundle -Dir $C.Recovery -Base $script:RecBase -Inventory ([ordered]@{ Version = '3.2.3'; AppServices = @((New-Record 'app01')) }) -Dictionary $PartialDict

        $Result = Merge-RecoveryData -GapBundlePath $C.Gap -RecoveryBundlePath $C.Recovery -OutputPath $C.Output -WarningAction SilentlyContinue

        ($Result.Warnings -join "`n") | Should -Match 'covers only'
    }

    It 'reports no warnings for a clean, dictionary-compatible, same-window merge' {
        $C = New-Case
        $GapDict = [ordered]@{ GeneratedAt = '2026-01-01 00:00:00'; ResourceIdMap = [ordered]@{ 'prod_shared' = '/id/shared' } }
        $RecDict = [ordered]@{ GeneratedAt = '2026-01-02 00:00:00'; ResourceIdMap = [ordered]@{ 'prod_shared' = '/id/shared' } }
        $Csv = "$script:CsvHeader`n{},Compute,m1,MET,eastus,vm,1,Hours,2026-01-01,2026-01-02,/id,eastus,,,"
        New-Bundle -Dir $C.Gap -Base $script:GapBase -Inventory ([ordered]@{ Version = '3.2.3'; VirtualMachines = @((New-Record 'vm01')) }) -ConsumptionCsv $Csv -Dictionary $GapDict
        New-Bundle -Dir $C.Recovery -Base $script:RecBase -Inventory ([ordered]@{ Version = '3.2.3'; VirtualMachines = @((New-Record 'vm01')) }) -ConsumptionCsv $Csv -Dictionary $RecDict

        $Result = Merge-RecoveryData -GapBundlePath $C.Gap -RecoveryBundlePath $C.Recovery -OutputPath $C.Output -RecoverConsumption -WarningAction SilentlyContinue

        @($Result.Warnings).Count | Should -Be 0
    }
}

Describe 'Merge-RecoveryData dictionary merge and packaging' {

    It 'merges the obfuscation dictionaries as a union and returns its path' {
        $C = New-Case
        $GapDict = [ordered]@{
            GeneratedAt         = '2026-01-01 00:00:00'
            ResourceIdMap       = [ordered]@{ 'prod_tokA' = '/id/a' }
            SubscriptionNameMap = [ordered]@{ 'prod_subtok' = 'Gap Sub' }
        }
        # Seeded recovery: it shares the gap's token and adds one of its own.
        $RecDict = [ordered]@{
            GeneratedAt   = '2026-01-02 00:00:00'
            ResourceIdMap = [ordered]@{ 'prod_tokA' = '/id/a'; 'prod_tokB' = '/id/b' }
            TagMap        = [ordered]@{ 'prod_tagtok' = 'payments' }
        }
        New-Bundle -Dir $C.Gap -Base $script:GapBase -Inventory ([ordered]@{ Version = '3.2.3'; VirtualMachines = @((New-Record 'vm01')) }) -Dictionary $GapDict
        New-Bundle -Dir $C.Recovery -Base $script:RecBase -Inventory ([ordered]@{ Version = '3.2.3'; AppServices = @((New-Record 'app01')) }) -Dictionary $RecDict

        $Result = Merge-RecoveryData -GapBundlePath $C.Gap -RecoveryBundlePath $C.Recovery -OutputPath $C.Output

        $Result.OutputDictionary | Should -Not -BeNullOrEmpty
        Test-Path -Path $Result.OutputDictionary | Should -BeTrue
        $Dict = Get-Content -Path $Result.OutputDictionary -Raw | ConvertFrom-Json
        $Dict.ResourceIdMap.PSObject.Properties.Name | Should -Contain 'prod_tokA' -Because 'gap entries are retained'
        $Dict.ResourceIdMap.PSObject.Properties.Name | Should -Contain 'prod_tokB' -Because 'recovery-only entries are added (union)'
        $Dict.PSObject.Properties.Name | Should -Contain 'TagMap' -Because 'a map present only in the recovery dictionary is added'
    }

    It 'never includes the obfuscation dictionary in the output zip' {
        $C = New-Case
        $GapDict = [ordered]@{ GeneratedAt = '2026-01-01 00:00:00'; ResourceIdMap = [ordered]@{ 'prod_tokA' = '/id/a' } }
        New-Bundle -Dir $C.Gap -Base $script:GapBase -Inventory ([ordered]@{ Version = '3.2.3'; VirtualMachines = @((New-Record 'vm01')) }) -Dictionary $GapDict
        New-Bundle -Dir $C.Recovery -Base $script:RecBase -Inventory ([ordered]@{ Version = '3.2.3'; AppServices = @((New-Record 'app01')) }) -Dictionary $GapDict

        $Result = Merge-RecoveryData -GapBundlePath $C.Gap -RecoveryBundlePath $C.Recovery -OutputPath $C.Output

        $Entries = Get-ZipEntryNames -ZipPath $Result.OutputZip
        ($Entries | Where-Object { $_ -like 'ObfuscationDictionary_*' }) | Should -BeNullOrEmpty -Because 'the dictionary maps back to real values and must never ship'
        ($Entries | Where-Object { $_ -like 'Inventory_*.json' }) | Should -Not -BeNullOrEmpty
        ($Entries | Where-Object { $_ -like '*.html' }) | Should -Not -BeNullOrEmpty
    }

    It 'does not mutate the source gap or recovery bundles' {
        $C = New-Case
        New-Bundle -Dir $C.Gap -Base $script:GapBase -Inventory ([ordered]@{ Version = '3.2.3'; VirtualMachines = @((New-Record 'vm01')) })
        New-Bundle -Dir $C.Recovery -Base $script:RecBase -Inventory ([ordered]@{ Version = '3.2.3'; AppServices = @((New-Record 'app01')) })
        $GapInvPath = Join-Path $C.Gap ('Inventory_{0}.json' -f $script:GapBase)
        $RecInvPath = Join-Path $C.Recovery ('Inventory_{0}.json' -f $script:RecBase)
        $GapBefore = Get-Content -Path $GapInvPath -Raw
        $RecBefore = Get-Content -Path $RecInvPath -Raw

        $null = Merge-RecoveryData -GapBundlePath $C.Gap -RecoveryBundlePath $C.Recovery -OutputPath $C.Output

        (Get-Content -Path $GapInvPath -Raw) | Should -Be $GapBefore -Because 'the merge writes to OutputPath only, never back into the gap bundle'
        (Get-Content -Path $RecInvPath -Raw) | Should -Be $RecBefore -Because 'the recovery bundle is read-only input'
    }

    It 'zips only this bundle''s files when -OutputPath already holds another report''s merge' {
        $First = New-Case
        $Second = New-Case
        $Control = New-Case
        $OtherBase = 'OtherReport_20260103_000000'
        $SharedOutput = Join-Path $script:TmpRoot ('shared_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
        $GapDict = [ordered]@{ GeneratedAt = '2026-01-01 00:00:00'; ResourceIdMap = [ordered]@{ 'prod_tokA' = '/id/a' } }

        # A plain report merged first, then an obfuscated report merged into the same folder.
        New-Bundle -Dir $First.Gap -Base $OtherBase -Inventory ([ordered]@{ Version = '3.2.3'; VirtualMachines = @((New-Record 'web-prod-01')) }) -MetricsFiles @{ '__0' = '{"Metrics":["plain"]}' }
        New-Bundle -Dir $First.Recovery -Base $script:RecBase -Inventory ([ordered]@{ Version = '3.2.3'; AppServices = @((New-Record 'app-prod-01')) })
        New-Bundle -Dir $Second.Gap -Base $script:GapBase -Inventory ([ordered]@{ Version = '3.2.3'; VirtualMachines = @((New-Record 'vm01')) }) -MetricsFiles @{ '__0' = '{"Metrics":["obf"]}' } -Dictionary $GapDict
        New-Bundle -Dir $Second.Recovery -Base $script:RecBase -Inventory ([ordered]@{ Version = '3.2.3'; AppServices = @((New-Record 'app01')) }) -Dictionary $GapDict

        $null = Merge-RecoveryData -GapBundlePath $First.Gap -RecoveryBundlePath $First.Recovery -OutputPath $SharedOutput -WarningAction SilentlyContinue
        $Result = Merge-RecoveryData -GapBundlePath $Second.Gap -RecoveryBundlePath $Second.Recovery -OutputPath $SharedOutput -WarningAction SilentlyContinue
        $Fresh = Merge-RecoveryData -GapBundlePath $Second.Gap -RecoveryBundlePath $Second.Recovery -OutputPath $Control.Output -WarningAction SilentlyContinue

        $Entries = Get-ZipEntryNames -ZipPath $Result.OutputZip
        ($Entries | Where-Object { $_ -like "*$OtherBase*" }) | Should -BeNullOrEmpty -Because 'the earlier merge''s inventory and metrics in the same folder belong to another report'
        ($Entries | Sort-Object) | Should -Be (Get-ZipEntryNames -ZipPath $Fresh.OutputZip | Sort-Object) -Because 'a reused folder zips the same files as a new one'
    }

    It 'zips only the recovered metrics when a merge is repeated with -RecoverMetrics into the same folder' {
        $C = New-Case
        New-Bundle -Dir $C.Gap -Base $script:GapBase -Inventory ([ordered]@{ Version = '3.2.3'; VirtualMachines = @((New-Record 'vm01')) }) -MetricsFiles @{ '__0' = '{"Metrics":["gap-0"]}'; '__1' = '{"Metrics":["gap-1"]}'; '__2' = '{"Metrics":["gap-2"]}' }
        New-Bundle -Dir $C.Recovery -Base $script:RecBase -Inventory ([ordered]@{ Version = '3.2.3'; VirtualMachines = @((New-Record 'vm01')) }) -MetricsFiles @{ '__0' = '{"Metrics":["rec-0"]}' }

        $null = Merge-RecoveryData -GapBundlePath $C.Gap -RecoveryBundlePath $C.Recovery -OutputPath $C.Output -WarningAction SilentlyContinue
        $Result = Merge-RecoveryData -GapBundlePath $C.Gap -RecoveryBundlePath $C.Recovery -OutputPath $C.Output -RecoverMetrics -WarningAction SilentlyContinue

        $Result.MetricsSource | Should -Be 'recovery'
        $MetricsEntries = @(Get-ZipEntryNames -ZipPath $Result.OutputZip | Where-Object { $_ -like 'Metrics_*.json' })
        $MetricsEntries | Should -Be @(('Metrics_{0}__0.json' -f $script:GapBase)) -Because 'the first merge''s gap batches __1 and __2 are not part of the recovered metrics'
    }
}

Describe 'Merge-RecoveryData with no report generator next to it' {
    It 'stops before writing anything when Extension/Summary.ps1 is missing' {
        $Root = Join-Path $script:TmpRoot ('nosummary_' + [guid]::NewGuid().ToString('N').Substring(0, 6))
        $Fn = Join-Path $Root 'Functions'
        New-Item -ItemType Directory -Path $Fn -Force | Out-Null
        foreach ($F in 'RecoveryMerge.Functions.ps1', 'InventoryJson.Functions.ps1') { Copy-Item -LiteralPath (Join-Path (Split-Path $script:FnFile -Parent) $F) -Destination $Fn }
        $C = New-Case
        New-Bundle -Dir $C.Gap -Base $script:GapBase -Inventory ([ordered]@{ Version = '3.2.3'; VirtualMachines = @((New-Record 'vm01')) })
        New-Bundle -Dir $C.Recovery -Base $script:RecBase -Inventory ([ordered]@{ Version = '3.2.3'; AppServices = @((New-Record 'app01')) })
        $Pwsh = (Get-Process -Id $PID).Path
        $Cmd = ". '{0}'; try {{ Merge-RecoveryData -GapBundlePath '{1}' -RecoveryBundlePath '{2}' -OutputPath '{3}' -WarningAction SilentlyContinue | Out-Null; 'no-stop' }} catch {{ 'STOP ' + `$_.Exception.Message }}" -f (Join-Path $Fn 'RecoveryMerge.Functions.ps1'), $C.Gap, $C.Recovery, $C.Output
        $Out = (& $Pwsh -NoProfile -NonInteractive -Command $Cmd 2>&1 | Out-String)
        $Out | Should -Match 'STOP Merge-RecoveryData: report generator not found'
        Test-Path -LiteralPath $C.Output | Should -BeFalse -Because 'nothing is written before the stop'
    }
}

