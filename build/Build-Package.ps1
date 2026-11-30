[CmdletBinding()]
param([string]$OutputDirectory)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2

if (!$OutputDirectory) { $OutputDirectory = Join-Path $PSScriptRoot '..\dist' }
$app = (Resolve-Path -LiteralPath (Join-Path $PSScriptRoot '..\app')).ProviderPath
$versionFile = [IO.File]::ReadAllText((Join-Path $app 'PC_Cleaner.ps1'))
$versionMatch = [regex]::Match($versionFile, '(?m)^\$script:PcVersion\s*=\s*''(\d+\.\d+(?:\.\d+)?)''\s*$')
if (!$versionMatch.Success) { throw 'Не удалось определить версию из PC_Cleaner.ps1.' }
$version = $versionMatch.Groups[1].Value
$parsed = [Version]::Parse($version)
$assemblyVersion = '{0}.{1}.{2}.0' -f $parsed.Major,$parsed.Minor,[Math]::Max(0,$parsed.Build)
$name = 'PC_Cleaner_Universal_v' + $version.Replace('.','_')
$utf8 = [Text.UTF8Encoding]::new($true)
$compiler = Join-Path $env:SystemRoot 'Microsoft.NET\Framework\v4.0.30319\csc.exe'
if (!(Test-Path -LiteralPath $compiler -PathType Leaf)) { throw 'Требуется компилятор штатного .NET Framework 4.x для Windows.' }

$out = [IO.Path]::GetFullPath($ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($OutputDirectory))
[void][IO.Directory]::CreateDirectory($out)
$bundle = Join-Path $out $name
$archive = Join-Path $out ($name + '.zip')
foreach ($path in @($bundle,$archive)) {
    if (Test-Path -LiteralPath $path) { throw "Выпуск уже существует: $path. Укажи пустую папку для сборки." }
}
$sources = @(Get-ChildItem -LiteralPath $app -Force | Sort-Object Name)
foreach ($entry in $sources) {
    if ($entry -isnot [IO.FileInfo] -or ($entry.Attributes -band [IO.FileAttributes]::ReparsePoint) -or
        $entry.Extension -notin @('.ps1','.xaml','.cs','.cmd','.ico','.txt') -or $entry.Name -eq 'SHA256SUMS.txt') {
        throw "Неожиданный файл в app: $($entry.Name)"
    }
}

$staging = Join-Path $out ('.build-' + [guid]::NewGuid().ToString('N'))
$stageBundle = Join-Path $staging $name
$stageZip = Join-Path $staging ($name + '.zip')
[void][IO.Directory]::CreateDirectory($stageBundle)
try {
    foreach ($entry in $sources) {
        $target = Join-Path $stageBundle $entry.Name
        if ($entry.Extension -in @('.ps1','.txt')) {
            [IO.File]::WriteAllText($target,[IO.File]::ReadAllText($entry.FullName),$utf8)
        } else { [IO.File]::Copy($entry.FullName,$target) }
    }
    $metadata = Join-Path $staging 'AssemblyInfo.cs'
    [IO.File]::WriteAllText($metadata,(@"
using System.Reflection;
[assembly: AssemblyProduct("PC Cleaner Universal")]
[assembly: AssemblyTitle("PC Cleaner")]
[assembly: AssemblyDescription("PC Cleaner for Windows")]
[assembly: AssemblyVersion("$assemblyVersion")]
[assembly: AssemblyFileVersion("$assemblyVersion")]
"@),$utf8)
    $nativeFiles = 'Native.cs','VolumeNative.cs','DuplicateIndex.cs','CopyVerifyNative.cs' | ForEach-Object { Join-Path $app $_ }
    $native = Join-Path $stageBundle 'PcCleaner.Native.dll'
    $launcher = Join-Path $stageBundle 'PcCleaner.exe'
    $icon = Join-Path $app 'PcCleaner.ico'
    & $compiler /nologo /target:library /platform:anycpu /optimize+ /codepage:65001 "/out:$native" $metadata @nativeFiles
    if ($LASTEXITCODE -ne 0) { throw 'Ошибка сборки PcCleaner.Native.dll.' }
    & $compiler /nologo /target:winexe /platform:anycpu /optimize+ /codepage:65001 "/out:$launcher" "/win32icon:$icon" /reference:System.Windows.Forms.dll $metadata (Join-Path $app 'GuiLauncher.cs')
    if ($LASTEXITCODE -ne 0) { throw 'Ошибка сборки PcCleaner.exe.' }
    $sums = @(Get-ChildItem -LiteralPath $stageBundle -File | Sort-Object Name | ForEach-Object {
        '{0}  {1}' -f (Get-FileHash -Algorithm SHA256 -LiteralPath $_.FullName).Hash.ToLowerInvariant(),$_.Name
    })
    [IO.File]::WriteAllLines((Join-Path $stageBundle 'SHA256SUMS.txt'),[string[]]$sums,$utf8)
    Compress-Archive -LiteralPath $stageBundle -DestinationPath $stageZip -CompressionLevel Optimal
    [IO.Directory]::Move($stageBundle,$bundle)
    [IO.File]::Move($stageZip,$archive)
    Write-Output "Готовый комплект $bundle"
    Write-Output "Переносимый архив $archive"
} finally {
    if (Test-Path -LiteralPath $staging) {
        $directory = Get-Item -LiteralPath $staging -Force
        if ($directory.Parent.FullName -ne $out -or ($directory.Attributes -band [IO.FileAttributes]::ReparsePoint) -or
            $directory.Name -cnotmatch '^\.build-[a-f0-9]{32}$') { throw 'Непредвиденное расположение временной папки сборки.' }
        Remove-Item -LiteralPath $directory.FullName -Recurse -Force
    }
}
