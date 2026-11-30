param([Parameter(Mandatory)][string]$Package)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. (Join-Path $Package 'Explorer.ps1')

function Assert-Explorer($Condition, [string] $Message) {
    if (-not $Condition) { throw $Message }
}

$fixture = Join-Path $PSScriptRoot ('explorer-qa-' + [guid]::NewGuid().ToString('N'))
$root = Join-Path $fixture 'root [literal], with spaces'
$alpha = Join-Path $root 'alpha'
$nested = Join-Path $alpha 'nested'
$beta = Join-Path $root 'empty'
$external = Join-Path $fixture 'external'
foreach ($dir in @($nested, $beta, $external)) { [void] [IO.Directory]::CreateDirectory($dir) }
$directFile = Join-Path $root 'plain, direct.txt'
[IO.File]::WriteAllBytes($directFile, [byte[]]::new(64))
[IO.File]::WriteAllBytes((Join-Path $alpha 'alpha.txt'), [byte[]]::new(32))
[IO.File]::WriteAllBytes((Join-Path $nested 'nested.txt'), [byte[]]::new(128))
[IO.File]::WriteAllBytes((Join-Path $external 'unseen.txt'), [byte[]]::new(4096))
$results = @(Get-PcFolderBreakdown $root -OnProgress { 'ignore incidental callback output' })
Assert-Explorer ($results.Count -eq 1) 'Expected one breakdown result'
$report = $results[0]
Assert-Explorer ($report.Root -ceq $root -and $report.Up -ceq $fixture -and $report.DriveRoot -ceq [IO.Path]::GetPathRoot($root)) 'Unexpected navigation paths'
Assert-Explorer ($report.Bytes -eq 224 -and $report.Files -eq 3 -and $report.Directories -eq 3) 'Incorrect overall recursive totals'
Assert-Explorer ($report.Rows.Count -eq 3 -and -not $report.IsPartial) 'Incorrect immediate children'
$row = $report.Rows[0]
Assert-Explorer ($row.Path -ceq $alpha -and $row.Files -eq 2 -and $row.Directories -eq 1 -and $row.Bytes -eq 160 -and $row.CanEnter) 'Incorrect child recursive totals'
Assert-Explorer ($report.Rows[1].Path -ceq $directFile -and $report.Rows[1].Kind -eq 'File' -and -not $report.Rows[1].CanEnter) 'Incorrect file row'
Assert-Explorer ($report.Rows[2].Path -ceq $beta -and $report.Rows[2].HasSize -and $report.Rows[2].Bytes -eq 0) 'Empty folder should be measured'

$depth = Get-PcFolderBreakdown $root -MaxDepth 1
Assert-Explorer ($depth.IsPartial -and $depth.Bytes -eq 96 -and $depth.Files -eq 2) 'Depth limit was not respected'
$shallow = Get-PcFolderBreakdown $root -MaxDepth 0
Assert-Explorer ($shallow.IsPartial -and $shallow.IsLimited -and $shallow.Bytes -eq 64 -and $shallow.Rows.Count -eq 3) 'Shallow view hid known immediate folders'
$bounded = Get-PcFolderBreakdown $root -MaxEntries 4
Assert-Explorer ($bounded.IsPartial -and $bounded.IsLimited -and $bounded.Checked -eq 4 -and $bounded.Rows.Count -eq 3) 'Global entry budget was not respected'
$shortList = Get-PcFolderBreakdown $root -MaxChildren 2
Assert-Explorer ($shortList.ChildListPartial -and $shortList.IsPartial -and $shortList.Rows.Count -eq 2) 'Direct child list budget was not respected'

$junction = Join-Path $root 'do not follow'
[void] (New-Item -ItemType Junction -Path $junction -Target $external)
$linked = Get-PcFolderBreakdown $root
$linkedRow = $linked.Rows | Where-Object Path -CEQ $junction
Assert-Explorer ($linked.IsPartial -and $linked.Bytes -eq 224 -and -not $linkedRow.CanEnter -and $linkedRow.Status -eq 'Protected') 'Junction was followed or omitted from display'
$blocked = $false
try { Get-PcFolderBreakdown -Path $junction | Out-Null } catch { $blocked = $true }
Assert-Explorer $blocked 'Junction was accepted as selected root'
$nestedExternal = Join-Path $external 'deeper'
[void] [IO.Directory]::CreateDirectory($nestedExternal)
$blocked = $false
try { Get-PcFolderBreakdown -Path (Join-Path $junction 'deeper') | Out-Null } catch { $blocked = $true }
Assert-Explorer $blocked 'A junction in the selected path was followed'

$offlineFile = Join-Path $root 'offline.txt'
[IO.File]::WriteAllBytes($offlineFile, [byte[]]::new(1024))
try {
    [IO.File]::SetAttributes($offlineFile, [IO.FileAttributes]::Offline)
    Assert-Explorer (([IO.File]::GetAttributes($offlineFile) -band [IO.FileAttributes]::Offline) -ne 0) 'Could not set fixture offline attribute'
    $offline = Get-PcFolderBreakdown $root
    $offlineRow = $offline.Rows | Where-Object Path -CEQ $offlineFile
    Assert-Explorer ($offline.Bytes -eq 224 -and $offlineRow.Status -eq 'Protected' -and -not $offlineRow.HasSize) 'Offline file was measured'
} finally {
    [IO.File]::SetAttributes($offlineFile, [IO.FileAttributes]::Normal)
    [IO.File]::Delete($offlineFile)
}

$unreadable = Join-Path $root 'protected'
[void] [IO.Directory]::CreateDirectory($unreadable)
[IO.File]::WriteAllBytes((Join-Path $unreadable 'private.txt'), [byte[]]::new(107))
$originalAcl = Get-Acl -LiteralPath $unreadable
$restrictedAcl = Get-Acl -LiteralPath $unreadable
$sid = [Security.Principal.WindowsIdentity]::GetCurrent().User
$denyList = [Security.AccessControl.FileSystemAccessRule]::new(
    $sid, [Security.AccessControl.FileSystemRights]::ListDirectory, [Security.AccessControl.AccessControlType]::Deny)
$restrictedAcl.AddAccessRule($denyList)
try {
    Set-Acl -LiteralPath $unreadable -AclObject $restrictedAcl
    $protected = Get-PcFolderBreakdown $root
    $protectedRow = $protected.Rows | Where-Object Path -CEQ $unreadable
    Assert-Explorer ($protected.IsPartial -and $protected.Bytes -eq 224 -and $protectedRow.Status -eq 'Unavailable') 'Access denial was not handled'
} finally {
    Set-Acl -LiteralPath $unreadable -AclObject $originalAcl
}

$gone = Join-Path $fixture 'will-move'
$moved = Join-Path $fixture 'moved-away'
[void] [IO.Directory]::CreateDirectory($gone)
[IO.File]::WriteAllBytes((Join-Path $gone 'unseen-after-move.txt'), [byte[]]::new(107))
$vanished = Get-PcFolderBreakdown $gone -OnProgress {
    if ([IO.Directory]::Exists($gone)) { [IO.Directory]::Move($gone, $moved) }
}
Assert-Explorer ($vanished.IsPartial -and $vanished.ChildListPartial -and $vanished.Rows.Count -eq 0) 'Vanishing root was not handled'

$script:explorerCommands = [Collections.Generic.List[object]]::new()
$script:clipboardCommands = [Collections.Generic.List[string]]::new()
$script:inputCommands = [Collections.Generic.Queue[string]]::new()
function Start-Process {
    [CmdletBinding()] param([string] $FilePath, [string] $ArgumentList, [string] $WindowStyle)
    $script:explorerCommands.Add([pscustomobject] @{ File = $FilePath; Args = $ArgumentList; Style = $WindowStyle })
}
function Set-Clipboard {
    [CmdletBinding()] param([string] $Value)
    $script:clipboardCommands.Add($Value)
}
function Read-Host([string] $Prompt) { return $script:inputCommands.Dequeue() }
$current = Get-PcFolderBreakdown $root
$directNumber = [array]::IndexOf($current.Rows, ($current.Rows | Where-Object Path -CEQ $directFile)) + 1
$script:inputCommands.Enqueue('1')
$script:inputCommands.Enqueue('k')
$script:inputCommands.Enqueue('u')
$script:inputCommands.Enqueue([string] $directNumber)
$script:inputCommands.Enqueue("o $directNumber")
$script:inputCommands.Enqueue('o 1')
$script:inputCommands.Enqueue('0')
$display = @(Show-PcFolderExplorer -Path $root 6>&1)
Assert-Explorer ($script:clipboardCommands.Count -eq 1 -and $script:clipboardCommands[0] -ceq $alpha) 'Drill-in or copy path did not work'
Assert-Explorer (@($display | ForEach-Object { [string] $_ }) -ccontains $directFile) 'Selecting a file did not show its full path'
Assert-Explorer ($script:explorerCommands.Count -eq 2) 'Explorer actions did not run from the expected level'
Assert-Explorer ($script:explorerCommands[0].Args -ceq ('/select,"{0}"' -f $directFile)) 'File selection did not use quoted literal Explorer arguments'
Assert-Explorer ($script:explorerCommands[1].Args -ceq ('"{0}"' -f $alpha)) 'Explorer directory open did not use a quoted literal argument'
Assert-Explorer ($script:explorerCommands[0].File -ceq (Join-Path ([Environment]::GetFolderPath('Windows')) 'explorer.exe')) 'Explorer executable did not use the system path'
Open-PcExplorerLocation $report.DriveRoot
Assert-Explorer ($script:explorerCommands[2].Args -ceq $report.DriveRoot) 'Drive root opening used an ambiguous trailing slash argument'

Write-Output ('Folder explorer checks passed in ' + $PSVersionTable.PSVersion)
