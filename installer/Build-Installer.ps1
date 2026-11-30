[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$PayloadPath,
    [Parameter(Mandatory)][string]$OutputDirectory,
    [string]$MakensisPath,
    [ValidatePattern('^[a-zA-Z0-9_]{1,36}$')][string]$TestId
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2

if (!$MakensisPath) {
    $compiler = Get-Command makensis.exe -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($compiler) { $MakensisPath = $compiler.Source }
    else {
        foreach ($base in @(${env:ProgramFiles(x86)},$env:ProgramFiles)) {
            if (!$base) { continue }
            $candidate = Join-Path $base 'NSIS\makensis.exe'
            if (Test-Path -LiteralPath $candidate -PathType Leaf) { $MakensisPath = $candidate; break }
        }
    }
}
if (!$MakensisPath) { throw 'Install NSIS 3.13 or pass -MakensisPath to its makensis.exe.' }
$MakensisPath = (Resolve-Path -LiteralPath $MakensisPath).ProviderPath
$payload = (Resolve-Path -LiteralPath $PayloadPath).ProviderPath
$output = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($OutputDirectory)
$null = [IO.Directory]::CreateDirectory($output)
$manifestName = 'SHA256SUMS.txt'
$manifest = Join-Path $payload $manifestName
$entries = [Collections.Generic.List[string]]::new()
$names = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
[long]$total = 0
foreach ($line in [IO.File]::ReadAllLines($manifest,[Text.Encoding]::UTF8)) {
    if ($line -notmatch '^([0-9A-Fa-f]{64})  ([\p{L}\p{N}_. -]+)$') { throw "Invalid payload manifest line: $line" }
    $hash = $Matches[1]
    $name = $Matches[2]
    if ([IO.Path]::GetFileName($name) -cne $name -or $name -in @('.','..',$manifestName,'Uninstall.exe','.pc-cleaner-install') -or
        $name.TrimEnd(' ','.') -cne $name -or !$names.Add($name)) { throw "Invalid or duplicate payload name: $name" }
    $item = Get-Item -LiteralPath (Join-Path $payload $name) -Force
    if ($item -isnot [IO.FileInfo] -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) { throw "Unexpected payload item: $name" }
    if ((Get-FileHash -LiteralPath $item.FullName -Algorithm SHA256).Hash -ne $hash) { throw "Payload SHA-256 mismatch: $name" }
    $total += $item.Length
    $entries.Add($name)
}
foreach ($required in @('PcCleaner.exe','PcCleaner.Native.dll','PcCleaner.Gui.ps1','PcCleaner.ico','PC_Cleaner.ps1')) {
    if (!$names.Contains($required)) { throw "Required payload file missing: $required" }
}
$entries.Add($manifestName)
$total += (Get-Item -LiteralPath $manifest).Length
$appSource = [IO.File]::ReadAllText((Join-Path $payload 'PC_Cleaner.ps1'))
if ($appSource -notmatch '(?m)^\$script:PcVersion\s*=\s*[''"]([0-9]+(?:\.[0-9]+){1,3})[''"]') { throw 'PC Cleaner version not found.' }
$version = $Matches[1]
$versionResource = @($version.Split('.'))
while ($versionResource.Count -lt 4) { $versionResource += '0' }
$versionResource = $versionResource -join '.'
$setupName = 'PC_Cleaner_Setup_v' + $version.Replace('.','_')
if ($TestId) { $setupName += '_QA_' + $TestId }
$setup = Join-Path $output ($setupName + '.exe')

# Compiler receives only verified payload files and exact uninstall names.
$stage = Join-Path $output ('.pc-cleaner-setup-build-' + [Guid]::NewGuid().ToString('N'))
$null = [IO.Directory]::CreateDirectory($stage)
$utf8 = [Text.UTF8Encoding]::new($true)
$files = '!macro PcCleanerFiles' + "`r`n" + (($entries | ForEach-Object { '    File "${PAYLOAD}\' + $_ + '"' }) -join "`r`n") + "`r`n!macroend"
$delete = '!macro PcCleanerDelete ROOT' + "`r`n" + (($entries | ForEach-Object { '    Delete "${ROOT}\' + $_ + '"' }) -join "`r`n") + "`r`n!macroend"
$remaining = '!macro PcCleanerCheck ROOT FOUND' + "`r`n" + (($entries | ForEach-Object { '    IfFileExists "${ROOT}\' + $_ + '" ${FOUND} 0' }) -join "`r`n") + "`r`n!macroend"
$include = Join-Path $stage 'Payload.nsh'
$built = Join-Path $stage ($setupName + '.exe')
try {
    [IO.File]::WriteAllLines($include,[string[]]@($files,$delete,$remaining),$utf8)
    $compilerArguments = @('/V2','/WX',"/DPAYLOAD=$payload","/DFILE_LIST=$include","/DSETUP_FILE=$built","/DVERSION=$version",
        "/DVI_VERSION=$versionResource",('/DESTIMATED_KB=' + [int][Math]::Ceiling($total / 1KB)))
    if ($TestId) { $compilerArguments += "/DTEST_ID=$TestId" }
    $compilerArguments += Join-Path $PSScriptRoot 'PC-Cleaner.nsi'
    & $MakensisPath @compilerArguments | ForEach-Object { Write-Verbose $_ }
    if ($LASTEXITCODE -ne 0 -or !(Test-Path -LiteralPath $built -PathType Leaf)) { throw "NSIS build failed (exit code $LASTEXITCODE)." }
    [IO.File]::Copy($built,$setup,$true)
    $hash = (Get-FileHash -LiteralPath $setup -Algorithm SHA256).Hash.ToLowerInvariant()
    [IO.File]::WriteAllText(($setup + '.sha256'),"$hash  $setupName.exe`r`n",[Text.UTF8Encoding]::new($false))
    Get-Item -LiteralPath $setup
} finally {
    [IO.File]::Delete($include)
    [IO.File]::Delete($built)
    if ([IO.Directory]::Exists($stage)) { [IO.Directory]::Delete($stage,$false) }
}
