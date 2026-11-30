[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Package,
    [string]$SecondDriveTestRoot
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2
Add-Type -Path (Join-Path $Package 'PcCleaner.Native.dll')
. (Join-Path $Package 'GuiBackend.ps1')

function Get-PcTestDirectory([string]$Path) {
    $directory = Get-Item -LiteralPath $Path -Force
    if ($directory -isnot [IO.DirectoryInfo] -or [IO.Path]::GetPathRoot($directory.FullName) -notmatch '^[A-Z]:\\$') {
        throw 'Choose an existing local test directory.'
    }
    $ancestor = $directory
    while ($ancestor) {
        if ($ancestor.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw 'Test directories must be direct paths.' }
        $ancestor = $ancestor.Parent
    }
    $directory
}

$runId = 'PcCleaner.DeepTest-' + [guid]::NewGuid().ToString('N')
$profileParent = Get-PcTestDirectory $PSScriptRoot
$steamParent = if ($SecondDriveTestRoot) { Get-PcTestDirectory $SecondDriveTestRoot } else { $profileParent }
$profileFixture = Join-Path $profileParent.FullName $runId
$steamFixture = Join-Path $steamParent.FullName $runId
$script:testLocal = Join-Path $profileFixture 'Local'
$script:testRoaming = Join-Path $profileFixture 'Roaming'
$script:testSteam = Join-Path $steamFixture 'Steam'
$script:testChromeRunning = $true
$fixtureFiles = [Collections.Generic.List[string]]::new()

function Get-PcCatalogBase([Environment+SpecialFolder]$Folder) {
    if ($Folder -eq 'ApplicationData') { return $script:testRoaming }
    if ($Folder -eq 'LocalApplicationData') { return $script:testLocal }
}

function Get-PcSteamClientRoots { $script:testSteam }

function Test-PcProcessActive($Rule) {
    return $script:testChromeRunning -and $Rule.Processes -contains 'chrome'
}

function New-PcTestFile([string]$Base, [string]$Relative, [int]$Age = 90, [switch]$ReadOnly) {
    $path = Join-Path $Base $Relative
    $null = [IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($path))
    [IO.File]::WriteAllText($path, $Relative)
    $stamp = [DateTime]::UtcNow.AddDays(-$Age)
    [IO.File]::SetCreationTimeUtc($path,$stamp)
    [IO.File]::SetLastWriteTimeUtc($path,$stamp)
    if ($ReadOnly) { [IO.File]::SetAttributes($path,[IO.FileAttributes]::ReadOnly) }
    $fixtureFiles.Add($path)
    $path
}

function Assert-PcTestFiles($Report, [string[]]$Expected) {
    $actual = @($Report.Batches | ForEach-Object { $_.Plan.Files } | ForEach-Object { $_.Path })
    if ($Report.Files -ne $Expected.Count -or (Compare-Object $Expected $actual -CaseSensitive)) {
        throw "Unexpected $($Report.Mode) cleanup candidates."
    }
}

try {
    $quickFiles = @(
        (New-PcTestFile $script:testLocal 'Temp\old.tmp')
        (New-PcTestFile $script:testLocal 'D3DSCache\old.bin')
        (New-PcTestFile $script:testLocal 'CrashDumps\old.dmp')
    )
    $additional = @(
        (New-PcTestFile $script:testLocal 'NVIDIA\DXCache\old.nvph')
        (New-PcTestFile $script:testLocal 'AMD\VkCache\old.bin')
        (New-PcTestFile $script:testLocal 'Microsoft\Windows\Explorer\thumbcache_256.db')
        (New-PcTestFile $script:testLocal ('Mozilla\Firefox\Profiles\fixture.default\cache2\entries\' + ('A' * 40)))
        (New-PcTestFile $script:testRoaming 'Code\Code Cache\js\0123456789abcdef_0')
        (New-PcTestFile $script:testSteam 'steamapps\shadercache\12345\steam_pipeline_cache.foz')
    )
    $chromeFile = New-PcTestFile $script:testLocal 'Google\Chrome\User Data\Default\Cache\Cache_Data\f_000001'
    $null = New-PcTestFile $script:testLocal 'NVIDIA\DXCache\notes.txt'
    $null = New-PcTestFile $script:testLocal 'NVIDIA\DXCache\fresh.nvph' 3
    $null = New-PcTestFile $script:testLocal 'NVIDIA\DXCache\locked.bin' -ReadOnly
    $null = New-PcTestFile $script:testLocal 'Microsoft\Windows\Explorer\nested\thumbcache_256.db'
    $null = New-PcTestFile $script:testLocal 'Microsoft\Windows\Explorer\History.db'
    $null = New-PcTestFile $script:testLocal 'Google\Chrome\User Data\Default\Cache\private.docx'
    $null = New-PcTestFile $script:testLocal 'Google\Chrome\User Data\Default\Sessions\index'
    $null = New-PcTestFile $script:testLocal 'Google\Chrome\User Data\Default\Service Worker\CacheStorage\index'
    $null = New-PcTestFile $script:testRoaming 'Code\Session Storage\index'
    $null = New-PcTestFile $script:testSteam 'steamapps\shadercache\12345\custom.dxvk-cache'
    $null = New-PcTestFile $script:testSteam 'steamapps\common\game\steam_pipeline_cache.foz'
    $before = @(Get-FileHash -LiteralPath $fixtureFiles.ToArray() | Sort-Object Path | ForEach-Object Hash)

    $roots = @([IO.Path]::GetPathRoot($profileFixture), [IO.Path]::GetPathRoot($steamFixture)) | Select-Object -Unique
    $volumes = @(Get-PcLocalVolumes | Where-Object { $_.Root -in $roots -and $_.CanClean })
    if ($volumes.Count -ne @($roots).Count) { throw 'Test folders must be on cleanable volumes.' }
    $progress = [hashtable]::Synchronized(@{ Latest = $null })
    $request = @{ Volumes = $volumes; Progress = $progress }

    $quick = Invoke-PcGuiBackend 'RecommendedPlan' $request
    if ($quick.Mode -ne 'Quick') { throw 'Incorrect quick mode.' }
    Assert-PcTestFiles $quick $quickFiles
    $deep = Invoke-PcGuiBackend 'DeepPlan' $request
    Assert-PcTestFiles $deep @($quickFiles + $additional)
    if ($deep.Mode -ne 'Deep' -or $deep.Batches.Count -ne $volumes.Count -or !$deep.IsPartial) {
        throw 'Deep report did not show scope or partial results.'
    }
    if (!$($deep.Sources | Where-Object { $_.Root -like '*Chrome*' -and $_.State -eq 'Приложение запущено' }) -or
        ($deep.Sources | Where-Object { $_.Files -gt 0 -and !$_.Reason })) {
        throw 'Selected and skipped sources need explanations.'
    }
    if ($progress.Latest.Phase -ne 'Done' -or $progress.Latest.Checked -ne $deep.Checked) {
        throw 'Incorrect deep progress.'
    }
    $script:testChromeRunning = $false
    $closed = Invoke-PcGuiBackend 'DeepPlan' $request
    Assert-PcTestFiles $closed @($quickFiles + $additional + $chromeFile)
    $after = @(Get-FileHash -LiteralPath $fixtureFiles.ToArray() | Sort-Object Path | ForEach-Object Hash)
    if (Compare-Object $before $after -SyncWindow 0) { throw 'Cleanup scanning modified the test payload.' }
    Write-Output ('PASS {0} quick and {1} deep candidates on {2} volume(s), protected data excluded, all hashes unchanged.' -f $quick.Files,$closed.Files,$volumes.Count)
} finally {
    foreach ($path in (@($profileFixture,$steamFixture) | Select-Object -Unique)) {
        if (!(Test-Path -LiteralPath $path)) { continue }
        $directory = Get-PcTestDirectory $path
        if ($directory.FullName -ne $path -or $directory.Name -cne $runId -or
            $directory.Parent.FullName -notin @($profileParent.FullName,$steamParent.FullName)) {
            throw 'Unexpected fixture cleanup root.'
        }
        Remove-Item -LiteralPath $directory.FullName -Recurse -Force
    }
}
