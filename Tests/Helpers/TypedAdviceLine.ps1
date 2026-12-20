# The command a line of a run names, typed to the letter. Dot-source this file in a test's BeforeAll.
#
# A line of a run tells its reader how to change the command the run was started with. Two forms are read:
#
#   "the same command without -A or -B, with -C and -D" (or "with -C -D")
#       names the command that results: -A and -B are not in it, and -C and -D are. A switch after "with" that
#       the command holds already is in it once.
#   "the same command with -C -D in place of -A or -B"
#       names a change: -C -D go where -A or -B stood. They are put in also where the command holds one of them
#       already, so that switch is then given twice (PowerShell refuses a command that gives a switch twice).
#       With neither -A nor -B on the command, the line says "with -C -D": each one the command lacks is added.
#
# The reader changes the command only as the words say: it takes out no switch the line does not name, and none
# because it is there twice. A line in neither form throws, so a test that types a line knows what the line says.
#
#   Get-RdaTypedAdviceArguments -Line <the line> -Arguments <the switches the run was started with>
#       returns the switches of the command the line names, one by one (take them with @(...)).
function Get-RdaTypedAdviceArguments
{
    param([Parameter(Mandatory = $true)][string]$Line, [string[]]$Arguments = @())
    $Given = @($Arguments | Where-Object { $_ })
    $Result = [regex]::Match($Line, 'the same command without (?<Out>-[A-Za-z]+(?: or -[A-Za-z]+)*), with (?<In>-[A-Za-z]+(?:(?: and | )-[A-Za-z]+)*)')
    if ($Result.Success)
    {
        $Out = @($Result.Groups['Out'].Value -split ' or ')
        $Kept = @($Given | Where-Object { $Out -notcontains $_ })
        return [string[]]@($Kept + @($Result.Groups['In'].Value -split ' and | ' | Where-Object { $Kept -notcontains $_ }))
    }
    $Change = [regex]::Match($Line, 'the same command with (?<In>-[A-Za-z]+(?: -[A-Za-z]+)*) in place of (?<Out>-[A-Za-z]+(?: or -[A-Za-z]+)*)')
    if ($Change.Success)
    {
        $Out = @($Change.Groups['Out'].Value -split ' or ')
        $In = @($Change.Groups['In'].Value -split ' ')
        $Kept = @($Given | Where-Object { $Out -notcontains $_ })
        if ($Kept.Count -lt $Given.Count) { return [string[]]@($Kept + $In) }
        return [string[]]@($Given + @($In | Where-Object { $Given -notcontains $_ }))
    }
    throw ('This line names no command the test can type: ' + $Line)
}
