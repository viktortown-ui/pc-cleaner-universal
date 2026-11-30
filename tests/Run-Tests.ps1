[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Package,
    [string]$FixtureRoot = [Environment]::GetFolderPath('UserProfile'),
    [string]$SecondDriveTestRoot
)

Set-StrictMode -Version 2
$ErrorActionPreference = 'Stop'
$payload = (Resolve-Path -LiteralPath $Package).ProviderPath

function Resolve-PcTestParent([string]$Path) {
    $directory = Get-Item -LiteralPath $Path -Force
    if ($directory -isnot [IO.DirectoryInfo] -or [IO.Path]::GetPathRoot($directory.FullName) -notmatch '^[A-Z]:\\$') {
        throw "Test parent must be a local directory: $Path"
    }
    $current = $directory
    while ($current) {
        if ($current.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw "Redirected test parent: $($current.FullName)" }
        $current = $current.Parent
    }
    return $directory.FullName
}

$fixtureParent = Resolve-PcTestParent $FixtureRoot
$fixtureName = 'PcCleaner.Tests-' + [guid]::NewGuid().ToString('N')
$fixture = Join-Path $fixtureParent $fixtureName
$powerShell = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'

if (!(Test-Path -LiteralPath (Join-Path $payload 'PcCleaner.Native.dll') -PathType Leaf)) {
    throw 'Build or unpack the release and pass its payload directory in -Package.'
}
if (!(Test-Path -LiteralPath $fixtureParent -PathType Container) -or (Test-Path -LiteralPath $fixture)) {
    throw 'Cannot create an isolated test directory.'
}
if ($SecondDriveTestRoot) {
    $SecondDriveTestRoot = Resolve-PcTestParent $SecondDriveTestRoot
    if (!(Test-Path -LiteralPath $SecondDriveTestRoot -PathType Container) -or
        [IO.Path]::GetPathRoot($fixture) -ne 'C:\' -or [IO.Path]::GetPathRoot($SecondDriveTestRoot) -ne 'D:\') {
        throw 'Set -FixtureRoot on C: and -SecondDriveTestRoot on D: to test physical cross-drive duplicates.'
    }
}

$null = New-Item -ItemType Directory -Path $fixture
try {
    $names = @('Test-ConsoleMenu.ps1', 'Test-FolderExplorer.ps1', 'Test-Dashboard.ps1',
        'Test-CleanupReview.ps1', 'Test-CleanupApproval.ps1', 'Test-Recommendations.ps1', 'Test-DeepCleanup.ps1', 'Test-Maintenance.ps1',
        'Test-Search.ps1', 'Test-LargestFiles.ps1', 'Test-CopyVerify.ps1')
    if ($SecondDriveTestRoot) { $names += 'Test-CrossDriveDuplicates.ps1' }
    foreach ($name in $names) {
        $test = Join-Path $fixture $name
        [IO.File]::Copy((Join-Path $PSScriptRoot $name), $test)
        $options = @()
        if ($SecondDriveTestRoot -and $name -in @('Test-CopyVerify.ps1', 'Test-CrossDriveDuplicates.ps1', 'Test-DeepCleanup.ps1')) {
            $options = @('-SecondDriveTestRoot', $SecondDriveTestRoot)
        }
        Write-Output ('Running ' + $name)
        & $powerShell -NoLogo -NoProfile -STA -ExecutionPolicy Bypass -File $test -Package $payload @options
        if ($LASTEXITCODE -ne 0) { throw "$name failed with exit code $LASTEXITCODE" }
    }
    if (!$SecondDriveTestRoot) { Write-Output 'Cross-drive duplicates skipped. Provide -SecondDriveTestRoot to exercise physical C: and D:.' }
} finally {
    $directory = Get-Item -LiteralPath $fixture -Force
    if ($directory.FullName -ne $fixture -or $directory.Parent.FullName -ne $fixtureParent -or
        $directory.Name -cne $fixtureName -or ($directory.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        throw "Unexpected test cleanup location: $fixture"
    }
    $pending = [Collections.Generic.Stack[IO.DirectoryInfo]]::new()
    $pending.Push($directory)
    while ($pending.Count) {
        foreach ($entry in $pending.Pop().EnumerateFileSystemInfos()) {
            if ($entry.Attributes -band [IO.FileAttributes]::ReparsePoint) {
                if ($entry -is [IO.DirectoryInfo]) { [IO.Directory]::Delete($entry.FullName) }
                else { [IO.File]::Delete($entry.FullName) }
            } elseif ($entry -is [IO.DirectoryInfo]) { $pending.Push($entry) }
        }
    }
    Remove-Item -LiteralPath $directory.FullName -Recurse -Force
}
