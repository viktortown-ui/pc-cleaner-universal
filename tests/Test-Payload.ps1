[CmdletBinding()]
param([Parameter(Mandatory)][string]$Package)

Set-StrictMode -Version 2
$ErrorActionPreference = 'Stop'
$root = (Resolve-Path -LiteralPath $Package).ProviderPath
$manifest = Join-Path $root 'SHA256SUMS.txt'
$seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
foreach ($entry in Get-Content -LiteralPath $manifest -Encoding UTF8) {
    if ($entry -notmatch '^([a-f0-9]{64})  ([^\\/:]+)$') { throw 'Invalid manifest line.' }
    $hash = $Matches[1]
    $name = $Matches[2]
    if ($name -in @('.', '..', 'SHA256SUMS.txt') -or !$seen.Add($name)) { throw "Invalid manifest filename: $name" }
    $file = Get-Item -LiteralPath (Join-Path $root $name) -Force
    if ($file -isnot [IO.FileInfo] -or $file.DirectoryName -ne $root -or
        ($file.Attributes -band [IO.FileAttributes]::ReparsePoint) -or
        (Get-FileHash -LiteralPath $file.FullName -Algorithm SHA256).Hash -ne $hash) {
        throw "Payload verification failed: $name"
    }
}
foreach ($required in @('PcCleaner.exe', 'PcCleaner.Native.dll', 'PcCleaner.Gui.ps1', 'MainWindow.xaml')) {
    if (!$seen.Contains($required)) { throw "Payload file missing from manifest: $required" }
}
$entries = @(Get-ChildItem -LiteralPath $root -Force)
if ($entries.Count -ne $seen.Count + 1) { throw 'Unexpected payload files.' }
Write-Output ('Verified {0} SHA-256 checksums.' -f $seen.Count)
