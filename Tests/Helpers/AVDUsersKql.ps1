# The AVD user counts query (Services/Compute/AVDUsers.ps1), run on fixture rows, for Tests/AVDUsersKql.Tests.ps1.
#
# The query is the text the collector sends, word for word. Only its tables are given: WVDConnections and each
# workspace('<id>').WVDConnections become datatables of the fixture's rows, put in front of the query. A Kusto
# engine runs the result: the Azure Data Explorer Kusto emulator, a Linux container Microsoft ships
# (https://learn.microsoft.com/en-us/azure/data-explorer/kusto-emulator-install), on this machine. The tests read
# its address from RDA_KUSTO_URI (for example http://127.0.0.1:8080). Without it they use the answers recorded
# from such a run (Tests/Fixtures/AVDUsersKql.Recorded.json), each kept with the SHA-256 of the exact text that
# was run, so a changed query or fixture has no recorded answer and fails until it is run on an engine again.
#
# To record again: start the emulator, then run the tests with RDA_KUSTO_URI and RDA_KUSTO_RECORD=1.

# Each function is global: the tests call them from a Pester mock, which does not share their script scope.

# A datatable of fixture rows ({ TimeGenerated (UTC text); _ResourceId; SessionHostName; CorrelationId; State; UserName }).
function global:ConvertTo-AvdKqlDatatable
{
    param([Parameter(Mandatory = $true)][string]$Name, [object[]]$Rows = @())
    $Cells = foreach ($Row in @($Rows))
    {
        $Values = @(("datetime({0})" -f $Row.TimeGenerated))
        foreach ($Column in @('_ResourceId', 'SessionHostName', 'CorrelationId', 'State', 'UserName')) { $Values += ("'{0}'" -f ([string]$Row.$Column).Replace("'", "\'")) }
        $Values -join ', '
    }
    return ('let {0} = datatable(TimeGenerated:datetime, _ResourceId:string, SessionHostName:string, CorrelationId:string, State:string, UserName:string) [{1}];' -f $Name, (@($Cells) -join ",`n"))
}

# The text a Kusto engine runs: one datatable per workspace, then the collector's query with each
# workspace('<id>').WVDConnections named for its datatable. $Workspaces: ordered { customer id -> rows }; the
# first one is the workspace the query is sent to (its WVDConnections).
function global:New-AvdKqlRunText
{
    param([Parameter(Mandatory = $true)][string]$Query, [Parameter(Mandatory = $true)][System.Collections.Specialized.OrderedDictionary]$Workspaces)
    $Lines = [System.Collections.Generic.List[string]]::new()
    $Text = $Query
    $Index = 0
    foreach ($Customer in @($Workspaces.Keys))
    {
        if ($Index -eq 0) { $Lines.Add((ConvertTo-AvdKqlDatatable -Name 'WVDConnections' -Rows $Workspaces[$Customer])) }
        else
        {
            $Name = 'RdaWorkspace{0}' -f $Index
            $Lines.Add((ConvertTo-AvdKqlDatatable -Name $Name -Rows $Workspaces[$Customer]))
            $Reference = "workspace('{0}').WVDConnections" -f $Customer
            if (-not $Text.Contains($Reference, [System.StringComparison]::Ordinal)) { throw ('The query does not read {0}.' -f $Reference) }
            $Text = $Text.Replace($Reference, $Name)
        }
        $Index++
    }
    $Lines.Add($Text)
    return (($Lines -join "`n") -replace "`r`n", "`n")
}

function global:Get-AvdKqlTextHash
{
    param([Parameter(Mandatory = $true)][string]$Text)
    return [System.Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData([System.Text.Encoding]::UTF8.GetBytes($Text))).ToLowerInvariant()
}

# The first table of a Kusto engine's answer (REST v1: Tables[0] with Columns and Rows) as { Columns; Rows }.
function global:Invoke-AvdKqlEngine
{
    param([Parameter(Mandatory = $true)][string]$Uri, [Parameter(Mandatory = $true)][string]$Text)
    $Body = @{ db = 'NetDefaultDB'; csl = $Text } | ConvertTo-Json -Compress
    $Answer = Invoke-RestMethod -Method Post -Uri ($Uri.TrimEnd('/') + '/v1/rest/query') -ContentType 'application/json; charset=utf-8' -Body ([System.Text.Encoding]::UTF8.GetBytes($Body)) -ErrorAction Stop
    $Table = @($Answer.Tables)[0]
    return [pscustomobject]@{
        Columns = [string[]]@($Table.Columns | ForEach-Object { [string]$_.ColumnName })
        Rows    = @(@($Table.Rows) | ForEach-Object { , @($_) })
    }
}

# The recorded answer for $Name, or $null when there is none for exactly this text.
function global:Get-AvdKqlRecordedAnswer
{
    param([Parameter(Mandatory = $true)][string]$Path, [Parameter(Mandatory = $true)][string]$Name, [Parameter(Mandatory = $true)][string]$Text)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $null }
    $Record = (Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json).PSObject.Properties[$Name]
    if ($null -eq $Record -or [string]$Record.Value.Sha256 -cne (Get-AvdKqlTextHash -Text $Text)) { return $null }
    return [pscustomobject]@{
        Columns = [string[]]@($Record.Value.Columns)
        Rows    = @(@($Record.Value.Rows) | ForEach-Object { , @($_) })
    }
}

# Writes the engine's answer for $Name with the hash of the text it ran, keeping the other records.
function global:Save-AvdKqlRecordedAnswer
{
    param([Parameter(Mandatory = $true)][string]$Path, [Parameter(Mandatory = $true)][string]$Name, [Parameter(Mandatory = $true)][string]$Text, [Parameter(Mandatory = $true)]$Answer)
    $All = [ordered]@{}
    if (Test-Path -LiteralPath $Path -PathType Leaf)
    {
        foreach ($Property in (Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json).PSObject.Properties) { $All[$Property.Name] = $Property.Value }
    }
    # Sorted, so the file does not change when the engine gives the same rows in another order.
    $Sorted = @($Answer.Rows | Sort-Object -Property { (@($_) | ForEach-Object { [string]$_ }) -join '|' } -Culture ([System.Globalization.CultureInfo]::InvariantCulture))
    $All[$Name] = [ordered]@{ Sha256 = (Get-AvdKqlTextHash -Text $Text); Columns = @($Answer.Columns); Rows = @($Sorted | ForEach-Object { , @($_) }) }
    $Ordered = [ordered]@{}
    foreach ($Key in @($All.Keys | Sort-Object -Culture ([System.Globalization.CultureInfo]::InvariantCulture))) { $Ordered[$Key] = $All[$Key] }
    Set-Content -LiteralPath $Path -Value ($Ordered | ConvertTo-Json -Depth 6) -Encoding utf8NoBOM
}
