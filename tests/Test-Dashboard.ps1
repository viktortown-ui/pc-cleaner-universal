param([Parameter(Mandatory)][string]$Package)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$program = $Package
Add-Type -Path (Join-Path $program 'PcCleaner.Native.dll')
. (Join-Path $program 'Compat.ps1')
. (Join-Path $program 'Engine.ps1')
. (Join-Path $program 'Workspaces.ps1')
. (Join-Path $program 'Explorer.ps1')
. (Join-Path $program 'DashboardBackend.ps1')

function Assert-Dashboard($Condition,[string]$Message) {
    if (!$Condition) { throw $Message }
}

$token = [guid]::NewGuid().ToString('N')
$script:fixture = Join-Path $PSScriptRoot ('dashboard-qa-' + $token)
$script:scope = Join-Path $script:fixture 'scope [literal]'
$script:PcHomeStatePath = Join-Path $script:fixture 'no-state'
$script:PcStatePath = $script:PcHomeStatePath
$script:actualBreakdown = ${function:Get-PcFolderBreakdown}
$script:actualPlan = ${function:New-PcCleanupPlan}
$script:driveRoot = [IO.Path]::GetPathRoot($script:scope)
$volumeId = Get-PcLiveVolumeId $script:driveRoot
$volume = [pscustomobject]@{ Root=$script:driveRoot; VolumeId=$volumeId; CanClean=$true; TotalBytes=[uint64]1000; FreeBytes=[uint64]250 }
$script:scans = 0
$script:plans = 0
$script:lastPlan = $null
$script:folderFailure = $false
$script:planFailure = $false

function Get-PcDashboardCapacity($Volume) { [pscustomobject]@{ Total=[uint64]1000; Free=[uint64]250; Used=[uint64]750; Fresh=$true } }
function Get-PcFolderBreakdown([string]$Path,[int]$MaxSeconds,[int]$MaxEntries,[int]$MaxChildren,[scriptblock]$OnProgress) {
    Assert-Dashboard ($Path -ceq $script:driveRoot) 'Dashboard must target the selected drive root, not Request.Path'
    $script:scans++
    if ($script:folderFailure) { throw 'fixture folder failure' }
    & $script:actualBreakdown -Path $script:scope -MaxSeconds $MaxSeconds -MaxEntries $MaxEntries -MaxChildren $MaxChildren -OnProgress $OnProgress
}
function New-PcCleanupPlan($Volume,[object[]]$Rules,[int]$MaxSeconds,[scriptblock]$OnProgress) {
    $script:plans++
    if ($script:planFailure) { throw 'fixture rule failure' }
    foreach ($rule in $Rules) { Assert-Dashboard ($rule.Root.StartsWith($script:scope+'\',[StringComparison]::Ordinal)) 'Cleanup plan read outside fixture' }
    $script:lastPlan = & $script:actualPlan -Volume $Volume -Rules $Rules -MaxSeconds $MaxSeconds -OnProgress $OnProgress
    return $script:lastPlan
}
function Get-PcGuiKnownRules($Volume) {
    Assert-Dashboard ($Volume.Root -ceq $script:driveRoot) 'Canonical catalog did not receive the selected drive'
    return $script:fixtureRules
}
function New-DashboardFixtureRule($Id,$Group,$Name,$Processes=@()) {
    [pscustomobject]@{ Id=$Id; Group=$Group; Label=$Name; Root=(Join-Path $script:scope $Name); MinAgeDays=7
        Patterns=@('*.tmp'); Processes=$Processes; TopLevelOnly=$true }
}

Assert-Dashboard (![IO.Directory]::Exists($script:fixture) -and $volumeId) 'Fixture root exists or NTFS not in place'
[void][IO.Directory]::CreateDirectory($script:scope)
try {
    $ruleA = New-DashboardFixtureRule 'ok' 'Кэш браузеров' 'eligible'
    $ruleB = New-DashboardFixtureRule 'busy' 'Кэш приложений' 'running' @([Diagnostics.Process]::GetCurrentProcess().ProcessName)
    $ruleC = New-DashboardFixtureRule 'guard' 'Дампы приложений' 'restricted'
    $ruleD = New-DashboardFixtureRule 'missing' 'Кэш шейдеров Steam' 'not here'
    $script:fixtureRules = @($ruleA,$ruleB,$ruleC,$ruleD)
    foreach ($rule in @($ruleA,$ruleB,$ruleC)) { [void][IO.Directory]::CreateDirectory($rule.Root) }
    $old = Join-Path $ruleA.Root 'old.tmp'
    $recent = Join-Path $ruleA.Root 'fresh.tmp'
    $blocked = Join-Path $ruleC.Root 'protected.tmp'
    [IO.File]::WriteAllBytes($old,[byte[]]::new(1500))
    [IO.File]::WriteAllBytes($recent,[byte[]]::new(1))
    [IO.File]::WriteAllBytes($blocked,[byte[]]::new(2))
    $older = [DateTime]::UtcNow.AddDays(-20)
    [IO.File]::SetCreationTimeUtc($old,$older)
    [IO.File]::SetLastWriteTimeUtc($old,$older)
    [IO.File]::SetCreationTimeUtc($blocked,$older)
    [IO.File]::SetLastWriteTimeUtc($blocked,$older)
    [IO.File]::SetAttributes($blocked,[IO.FileAttributes]::ReadOnly)
    $progress = [hashtable]::Synchronized(@{})
    $overview = Invoke-PcGuiDiskOverview @{ Volume=$volume; Path='D:\'; Progress=$progress }
    Assert-Dashboard ($script:scans -eq 1 -and $script:plans -eq 1 -and [object]::ReferenceEquals($overview.Data.Plan,$script:lastPlan)) 'Dashboard repeated the scan/plan or rebuilt its exact draft'
    Assert-Dashboard ($overview.Volume.Root -ceq $script:driveRoot -and $overview.TotalBytes -eq 1000 -and $overview.FreeBytes -eq 250 -and $overview.UsedBytes -eq 750) 'Capacity and volume fields disagree'
    Assert-Dashboard ($overview.Folders.Count -eq 3 -and $overview.Folders[0].CanEnter -and $overview.Folders[0].Path -ceq $ruleA.Root -and $overview.Folders[0].Bytes -eq 1501 -and
        [Math]::Abs($overview.Folders[0].SharePercent - (1501.0/750*100)) -lt 0.0001) 'Largest folders or logical share computed incorrectly'
    Assert-Dashboard ($overview.Categories.Count -eq 3 -and $overview.CacheAvailable -and $overview.IsPartial -and $overview.Notes.Count -ge 2) 'Dashboard hid an incomplete source or retained missing-only category'
    $a = $overview.Categories | Where-Object Name -CEQ $ruleA.Group
    $b = $overview.Categories | Where-Object Name -CEQ $ruleB.Group
    $c = $overview.Categories | Where-Object Name -CEQ $ruleC.Group
    Assert-Dashboard ($a.Bytes -eq 1500 -and $a.Files -eq 1 -and $a.Recent -eq 1 -and $a.HasSize -and !$a.IsPartial -and
        $a.RuleIds[0] -ceq 'ok' -and $a.Description.Length -gt 15) 'Recognized exact plan category is wrong'
    Assert-Dashboard ($b.IsPartial -and !$b.HasSize -and $b.State -match 'запущены' -and
        $c.IsPartial -and !$c.HasSize -and $c.Skipped -eq 1) 'Running/protected categories were represented as fully measured zeros'
    Assert-Dashboard ($progress.Latest.Phase -eq 'Done' -and $progress.Latest.Checked -eq ($overview.FolderChecked+$overview.CacheChecked)) 'Progress did not report both read-only phases'
    Assert-Dashboard ($overview.Data.Plan.Files.Count -eq 1 -and $overview.Data.Plan.Files[0].Path -ceq $old -and
        !$([IO.Directory]::Exists($script:PcStatePath)) -and [IO.File]::Exists($old)) 'Overview changed filesystem or draft content'

    $readOnly = [pscustomobject]@{ Root=$script:driveRoot; VolumeId=$volumeId; CanClean=$false; TotalBytes=[uint64]1000; FreeBytes=[uint64]250 }
    $overview = Invoke-PcGuiDiskOverview ([pscustomobject]@{ Volume=$readOnly })
    Assert-Dashboard (!$overview.CacheAvailable -and !$overview.IsPartial -and $overview.Folders.Count -eq 3 -and $script:plans -eq 1) 'Read-only volume triggered cleanup plan or hid folder statistics'
    $script:folderFailure=$true
    $overview = Invoke-PcGuiDiskOverview @{ Volume=$volume }
    Assert-Dashboard ($overview.IsPartial -and $overview.Folders.Count -eq 0 -and $overview.CacheAvailable) 'Folder failure erased independent cache draft'
    $script:folderFailure=$false
    $script:planFailure=$true
    $overview = Invoke-PcGuiDiskOverview @{ Volume=$volume }
    Assert-Dashboard ($overview.IsPartial -and $overview.Folders.Count -eq 3 -and !$overview.CacheAvailable) 'Cache failure erased independent folders or exposed a partial plan'

    $limitedPlan = [pscustomobject]@{ IsLimited=$true; Sources=@([pscustomobject]@{ Id='ok'; State='Готово'; Bytes=0; Files=0; Skipped=0; Recent=0 }) }
    $limitedRows = @(Get-PcDashboardCategories $limitedPlan $script:fixtureRules)
    Assert-Dashboard ($limitedRows.Count -eq 4 -and @($limitedRows | Where-Object { !$_.IsPartial -or $_.HasSize }).Count -eq 0) 'Cutoff hid unvisited categories or showed unmeasured zeros'

    $outside = Join-Path $script:fixture 'outside the test scan'
    [void][IO.Directory]::CreateDirectory($outside)
    $junction = Join-Path $script:scope 'linked folder'
    [void](New-Item -ItemType Junction -Path $junction -Target $outside)
    try {
        $viewOnly = Invoke-PcGuiDiskOverview @{ Volume=$readOnly }
        $linked = $viewOnly.Folders | Where-Object Path -CEQ $junction
        Assert-Dashboard ($viewOnly.IsPartial -and $linked.IsPartial -and !$linked.HasSize -and !$linked.CanEnter -and
            $null -eq $linked.SharePercent) 'Redirected folder was marked measurable or openable'
    } finally { [IO.Directory]::Delete($junction) }

    $wrongVolume = [pscustomobject]@{ Root=$script:driveRoot; VolumeId='missing-simulated-volume'; CanClean=$true; TotalBytes=1000; FreeBytes=250 }
    $before = $script:scans
    $blockedVolume = $false
    try { Invoke-PcGuiDiskOverview @{ Volume=$wrongVolume } | Out-Null } catch { $blockedVolume = $true }
    Assert-Dashboard ($blockedVolume -and $script:scans -eq $before) 'Dashboard ignored selected volume identity'
    Write-Output ('Dashboard backend fixture passed in ' + $PSVersionTable.PSVersion)
} finally {
    $canonical = (Resolve-Path -LiteralPath $script:fixture).ProviderPath
    if ($canonical -cne $script:fixture -or !$canonical.EndsWith('dashboard-qa-'+$token,[StringComparison]::Ordinal) -or
        ([IO.File]::GetAttributes($canonical) -band [IO.FileAttributes]::ReparsePoint)) { throw 'Unsafe fixture cleanup path' }
    Remove-Item -LiteralPath $canonical -Recurse -Force -ErrorAction Stop
}
