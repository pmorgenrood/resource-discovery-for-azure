# The lines of a run with -Obfuscate, with the real names back in place of the
# tokens. Dot-source this file in a test's BeforeAll.
#
#   ConvertFrom-RdaMaskedRunText -Text <lines> -InventoryRoot <folder> [-HomeFolder <folder>]
#       reads the PrivateNames_*.csv files in that folder, as a person on the
#       machine of the run would, and gives each line as a run without -Obfuscate
#       prints it: '<token> (<token or its id part>)' as '<name> (<id>)', a token
#       alone as its name, an id part alone as the id, and '~' at the start of a
#       path as -HomeFolder. A token no file holds stays, so a test that looks for
#       the name does not find it.
#
# So a test of what a run does and says reads both kinds of run the same way, and
# also shows that every token it meets leads back to its name.
function ConvertFrom-RdaMaskedRunText
{
    param([AllowEmptyCollection()][AllowEmptyString()][string[]]$Text, [Parameter(Mandatory = $true)][string]$InventoryRoot, [string]$HomeFolder)
    $Rows = @{}
    foreach ($File in @(Get-ChildItem -LiteralPath $InventoryRoot -Filter 'PrivateNames_*.csv' -File -ErrorAction SilentlyContinue))
    {
        foreach ($Row in @(Import-Csv -LiteralPath $File.FullName))
        {
            $Rows[$Row.Token] = $Row
            $Rows[($Row.Token -replace '^.*_', '')] = $Row
        }
    }
    $Guid = '[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}'
    $Pair = [regex]("(?<Token>[a-z]+_(?:[a-z]+_)?$Guid) \((?:[a-z]+_(?:[a-z]+_)?)?$Guid\)")
    $One = [regex]("(?<Start>[a-z]+_(?:[a-z]+_)?)?$Guid")
    $PairText = { param($Match) $Row = $Rows[$Match.Groups['Token'].Value]; if ($null -ne $Row -and $Row.Name) { '{0} ({1})' -f $Row.Name, $Row.Id } else { $Match.Value } }
    $OneText = { param($Match) $Row = $Rows[$Match.Value]; if ($null -eq $Row) { $Match.Value } elseif ($Match.Groups['Start'].Success -and $Row.Name) { $Row.Name } else { $Row.Id } }
    return @(foreach ($Line in $Text)
        {
            $Line = $One.Replace($Pair.Replace($Line, $PairText), $OneText)
            if ($HomeFolder) { $Line = $Line -replace '(?<![\w~])~(?=[\\/])', $HomeFolder.Replace('$', '$$') }
            $Line
        })
}
