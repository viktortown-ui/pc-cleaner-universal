param([Parameter(Mandatory)][string]$Package)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2

Add-Type -Path (Join-Path $package 'PcCleaner.Native.dll')
. (Join-Path $package 'GuiBackend.ps1')
. (Join-Path $package 'RecommendedBackend.ps1')

$root = Join-Path $PSScriptRoot ('recommended66-backend-' + [guid]::NewGuid().ToString('N'))
$local = Join-Path $root 'Local'
$old = [datetime]::UtcNow.AddDays(-90)
$now = [datetime]::UtcNow

function Get-PcCatalogBase([Environment+SpecialFolder]$Folder) {
    if ($Folder -eq [Environment+SpecialFolder]::LocalApplicationData) { $local }
}

function Add-Fixture([string]$RelativePath, [int]$Length, [datetime]$Created, [datetime]$Written) {
    $path = Join-Path $local $RelativePath
    [IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($path)) | Out-Null
    [IO.File]::WriteAllBytes($path, [byte[]]::new($Length))
    [IO.File]::SetCreationTimeUtc($path, $Created)
    [IO.File]::SetLastWriteTimeUtc($path, $Written)
    return $path
}

$good = @(
    Add-Fixture 'Temp\offer.tmp' 31 $old $old
    Add-Fixture 'Temp\nested\offer.temp' 43 ($now.AddDays(-15)) ($now.AddDays(-15))
    Add-Fixture 'CrashDumps\offer.dmp' 59 $old $old
    Add-Fixture 'D3DSCache\offer.bin' 61 $old $old
)
$excluded = @(
    Add-Fixture 'Temp\cached.docx' 71 $old $old
    Add-Fixture 'Temp\new.tmp' 73 $now $old
    Add-Fixture 'Temp\changed.temp' 79 $old $now
    Add-Fixture 'Temp\below-age.temp' 81 ($now.AddDays(-13)) ($now.AddDays(-13))
    Add-Fixture 'CrashDumps\nested\leave.dmp' 83 $old $old
    Add-Fixture 'CrashDumps\notes.txt' 89 $old $old
    Add-Fixture 'Google\Chrome\User Data\Default\Cache\keep.bin' 97 $old $old
    Add-Fixture 'Downloads\keep.tmp' 101 $old $old
    Add-Fixture 'NVIDIA\DXCache\keep.bin' 103 $old $old
    Add-Fixture 'Want\keep.tmp' 107 $old $old
)
$before = @(Get-FileHash -LiteralPath ($good + $excluded) | Sort-Object Path | ForEach-Object Hash)
$volume = Get-PcLocalVolumes | Where-Object Root -eq ([IO.Path]::GetPathRoot($root)) | Select-Object -First 1
if (!$volume.CanClean) { throw 'Fixture disk is not cleanable' }
$progress = [hashtable]::Synchronized(@{ Latest=$null })
$report = Invoke-PcGuiRecommendedPlan @{ Volumes=@($volume); Progress=$progress }
if ($report.Batches.Count -ne 1 -or $report.Files -ne $good.Count -or $report.Bytes -ne 194 -or $report.IsPartial) {
    throw ('Incorrect recommendation summary: ' + ($report | ConvertTo-Json -Depth 4 -Compress))
}
if ($report.ScopeRoots.Count -ne 1 -or $report.ScopeRoots[0] -ne $volume.Root -or $progress.Latest.Phase -ne 'Done' -or
    $progress.Latest.Checked -ne $report.Checked) { throw 'Scope or progress mismatch' }
$plan = $report.Batches[0].Plan
if (@($plan.Files | Where-Object { $_.Path -notin $good -or !$_.Token -or !$_.Parent }).Count -or
    $report.Sources.Count -ne 3 -or @($report.Sources | Where-Object { !$_.Reason }).Count) { throw 'Unexpected proposed file or missing identity/reason' }
$after = @(Get-FileHash -LiteralPath ($good + $excluded) | Sort-Object Path | ForEach-Object Hash)
if (($before -join ':') -ne ($after -join ':')) { throw 'Recommendation mutated a file' }

$absent = Invoke-PcGuiRecommendedPlan @{ Volumes=@() }
if (!$absent.IsPartial -or $absent.Failures.Count -ne 1 -or $absent.Files -or $absent.Batches.Count) { throw 'Missing profile disk was treated as available' }
$wrongVolume = [pscustomobject]@{
    Root=$volume.Root; CanClean=$true; VolumeId='\\?\Volume{11111111-1111-1111-1111-111111111111}\'
}
$invalid = Invoke-PcGuiRecommendedPlan @{ Volumes=@($wrongVolume) }
if (!$invalid.IsPartial -or $invalid.Failures.Count -ne 1 -or $invalid.Files -or $invalid.Batches.Count) { throw 'Changed volume was treated as available' }

$protected = Add-Fixture 'Temp\protected.tmp' 127 $old $old
[IO.File]::SetAttributes($protected, [IO.FileAttributes]::ReadOnly)
$withProtected = Invoke-PcGuiRecommendedPlan @{ Volumes=@($volume) }
if (!$withProtected.IsPartial -or !$withProtected.Failures.Count -or $withProtected.Files -ne $good.Count -or
    $protected -in $withProtected.Batches[0].Plan.Files.Path) {
    throw ('The protected temporary file was not safely excluded and reported: ' +
        ($withProtected | Select-Object Files,Bytes,Checked,IsPartial,Sources,Failures | ConvertTo-Json -Depth 4 -Compress))
}

$catalogPlan = ${function:New-PcCleanupPlan}
function New-PcCleanupPlan {
    param($Volume, [object[]]$Rules, [int]$MaxSeconds, [scriptblock]$OnProgress)
    if ($MaxSeconds -ne 20) { throw 'Expected a bounded scan' }
    & $catalogPlan -Volume $Volume -Rules $Rules -MaxSeconds $MaxSeconds -OnProgress $OnProgress -MaxEntries 1
}
$limited = Invoke-PcGuiRecommendedPlan @{ Volumes=@($volume) }
if (!$limited.IsPartial -or $limited.Checked -ne 1 -or !$limited.Batches[0].Plan.IsLimited) { throw 'Scan-entry limit was not reflected in the recommendation' }

$cancelProgress = [hashtable]::Synchronized(@{ Latest=$null })
$runner = [PowerShell]::Create()
try {
    $null = $runner.AddScript({
        param($source, $profileFixture, $target, $progress)
        $ErrorActionPreference = 'Stop'
        Set-StrictMode -Version 2
        . (Join-Path $source 'GuiBackend.ps1')
        . (Join-Path $source 'RecommendedBackend.ps1')
        function Get-PcCatalogBase([Environment+SpecialFolder]$Folder) {
            if ($Folder -eq [Environment+SpecialFolder]::LocalApplicationData) { $profileFixture }
        }
        $realPlan = ${function:New-PcCleanupPlan}
        function New-PcCleanupPlan {
            param($Volume, [object[]]$Rules, [int]$MaxSeconds, [scriptblock]$OnProgress)
            $emitRealProgress = $OnProgress
            $slowProgress = {
                param($label, $entries)
                & $emitRealProgress $label $entries
                Start-Sleep -Seconds 3
            }
            & $realPlan -Volume $Volume -Rules $Rules -MaxSeconds $MaxSeconds -OnProgress $slowProgress
        }
        Invoke-PcGuiRecommendedPlan @{ Volumes=@($target); Progress=$progress }
    }.ToString()).AddArgument($package).AddArgument($local).AddArgument($volume).AddArgument($cancelProgress)
    $handle = $runner.BeginInvoke()
    $clock = [Diagnostics.Stopwatch]::StartNew()
    while (!$handle.IsCompleted -and $clock.Elapsed.TotalSeconds -lt 5 -and
        (!$cancelProgress.Latest -or $cancelProgress.Latest.Phase -ne 'Scan')) {
        Start-Sleep -Milliseconds 25
    }
    if (!$cancelProgress.Latest -or $cancelProgress.Latest.Phase -ne 'Scan') { throw 'Scan could not be started before cancellation' }
    $null = $runner.BeginStop($null, $null)
    if (!$handle.AsyncWaitHandle.WaitOne(2500)) { throw 'Stopping a running recommendation took too long' }
    try { $null = $runner.EndInvoke($handle); throw 'Cancellation returned a plan' }
    catch [Management.Automation.PipelineStoppedException] {}
    if ($cancelProgress.Latest.Phase -ne 'Scan') { throw 'Cancelled scan published a finished report' }
} finally { $runner.Dispose() }

Write-Output 'PASS recommendation allows only aged profile temporary files, DirectX cache and diagnostic dumps, excludes personal, protected or other app paths, checks token and volume, reports progress and limits, stops a running scan, and preserves original fixture hashes.'
