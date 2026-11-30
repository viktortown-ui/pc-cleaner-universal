$script:PcFullSearchIndexDirectory = Join-Path $script:PcLocal 'PC_Cleaner_Duplicate_Search'

function Get-PcGuiNewFullResultPath {
    return (Join-Path $script:PcFullSearchIndexDirectory ('pcdup-' + [Guid]::NewGuid().ToString('N') + '.sqlite'))
}

function Assert-PcGuiFullResultPath([string]$Path) {
    $full = [PcCleaner5.Native]::LocalPath($Path)
    if ([IO.Path]::GetDirectoryName($full) -cne $script:PcFullSearchIndexDirectory -or
        [IO.Path]::GetFileName($full) -cnotmatch '^pcdup-[a-f0-9]{32}\.sqlite$') {
        throw 'Недопустимый путь временного индекса поиска.'
    }
    return $full
}

function Remove-PcGuiFullResult([string]$Path) {
    if (!$Path) { return }
    $held = $null
    try {
        $full = Assert-PcGuiFullResultPath $Path
        $parent = [IO.Path]::GetDirectoryName($full)
        if (![IO.Directory]::Exists($parent)) { return }
        $held = [PcCleaner5.Native]::HoldDirectory($parent)
        foreach ($owned in @($full,($full + '-journal'),($full + '-wal'),($full + '-shm'))) {
            if (![IO.File]::Exists($owned)) { continue }
            $stamp = [PcCleaner5.Native]::Inspect($owned,$held)
            $locked = [PcCleaner5.Native]::LockFile($owned,$stamp.Token,$stamp.Parent)
            try { $locked.Erase() } finally { $locked.Dispose() }
        }
    } catch {
        Write-Verbose ('Не удалось удалить временный индекс: {0}' -f (Get-PcErrorText $_))
    } finally { if ($held) { $held.Dispose() } }
}

function Read-PcGuiFullResultPage($Index, [string]$ResultPath, [long]$Page, [object[]]$Roots,
                                  [long]$Checked, [bool]$IsPartial, [string]$Note) {
    $perPage = 500
    $totalPages = [Math]::Max(1, [long][Math]::Ceiling([double]$Index.ResultCount / $perPage))
    if ($Page -lt 1 -or $Page -gt $totalPages) { throw 'Страница результатов не существует.' }
    $scopeByRoot = @{}
    $liveByRoot = @{}
    foreach ($volume in $Roots) {
        $scopeByRoot[$volume.Root] = $volume
        $liveByRoot[$volume.Root] = $volume.CanClean -and (Get-PcLiveVolumeId $volume.Root) -eq $volume.VolumeId
    }
    $rows = @(foreach ($file in $Index.GetPage(($Page - 1) * [long]$perPage,$perPage)) {
        $volumeRoot = [IO.Path]::GetPathRoot($file.Path)
        if (!$scopeByRoot.ContainsKey($volumeRoot)) { throw 'Индекс содержит путь с другого диска.' }
        $group = 'Группа {0}  ·  {1} экз.' -f $file.GroupId,$file.GroupSize
        $saved = if ($liveByRoot[$volumeRoot]) { $file } else { $null }
        $modified = [datetime]::new($file.ModifiedTicks,[DateTimeKind]::Utc)
        New-PcGuiSearchRow $scopeByRoot[$volumeRoot] $file.Path $file.Bytes $modified $group $saved
    })
    return [pscustomobject]@{
        Root=($Roots.Root -join ' и '); Rows=$rows; Checked=$Checked; Matches=$Index.ResultCount
        Groups=$Index.GroupCount; CrossGroups=$Index.CrossVolumeGroupCount; IsPartial=$IsPartial; Note=$Note
        FullResultPath=$ResultPath; PageSize=$perPage; Page=$Page; TotalPages=$totalPages
    }
}

function Invoke-PcGuiFullFileSearch($Request) {
    $resultPath = Assert-PcGuiFullResultPath $Request.ResultPath
    $roots = @($Request.Roots)
    if ($roots.Count -ne 2 -or @($roots | Where-Object { $_.Root -in @('C:\','D:\') }).Count -ne 2 -or
        $roots[0].Root -eq $roots[1].Root -or $roots[0].VolumeId -eq $roots[1].VolumeId) {
        throw 'Для совместного полного поиска выбери локальные диски C: и D:.'
    }
    $notes = [Collections.Generic.List[string]]::new()
    $volumeIds = @{}
    $paths = @(foreach ($vol in $roots) {
        if ($vol.CanClean -and $vol.VolumeId -and (Get-PcLiveVolumeId $vol.Root) -eq $vol.VolumeId) {
            $volumeIds[$vol.Root] = $vol.VolumeId
            $vol.Root
        } else { $notes.Add(('{0} недоступен или был заменён' -f $vol.Root)) }
    })
    if (!$paths.Count) { throw 'Диски C: и D: недоступны для поиска.' }
    $token = $Request.Cancellation
    $token.ThrowIfCancellationRequested()
    $null = New-PcChildDirectory $script:PcLocal ([IO.Path]::GetFileName($script:PcFullSearchIndexDirectory))
    $parent = [PcCleaner5.Native]::HoldDirectory($script:PcFullSearchIndexDirectory)
    $index = $null
    $ownsPath = $false
    $keepIndex = $false
    try {
        # Reserve the exact name before SQLite opens it.
        $reservation = [IO.FileStream]::new($resultPath,[IO.FileMode]::CreateNew,[IO.FileAccess]::Write,[IO.FileShare]::None)
        $ownsPath = $true
        $reservation.Dispose()
        $index = [PcCleaner5.DuplicateIndex]::new($resultPath,$token)
        $progress = $Request.Progress
        $arguments = @{
            Paths=$paths; Index=$index; Cancellation=$token; ExcludeDirectory=@($script:PcFullSearchIndexDirectory)
            ExpectedVolumeIds=$volumeIds
            OnProgress={ param($sample) $progress['Latest'] = $sample }
        }
        $result = Get-PcFullDuplicateSearch @arguments
        foreach ($failure in $result.FailedRoots) { $notes.Add(('{0} — {1}' -f $failure.Path,$failure.Problem)) }
        if ($result.Skipped) { $notes.Add(('пропущено {0:N0} недоступных, защищённых или изменившихся объектов' -f $result.Skipped)) }
        $partial = $result.IsPartial -or $notes.Count -gt 0
        $page = Read-PcGuiFullResultPage $index $resultPath 1 $roots $result.EntriesChecked $partial ($notes.ToArray() -join ', ')
        $token.ThrowIfCancellationRequested()
        $keepIndex = $index.ResultCount -gt 0
        if (!$keepIndex) { $page.FullResultPath = '' }
        return $page
    } finally {
        if ($index) { $index.Dispose() }
        $parent.Dispose()
        if ($ownsPath -and !$keepIndex) { Remove-PcGuiFullResult $resultPath }
    }
}

function Invoke-PcGuiFullFileSearchPage($Request) {
    $resultPath = Assert-PcGuiFullResultPath $Request.ResultPath
    $held = [PcCleaner5.Native]::HoldDirectory($script:PcFullSearchIndexDirectory)
    $index = $null
    try {
        $null = [PcCleaner5.Native]::Inspect($resultPath,$held)
        $index = [PcCleaner5.DuplicateIndex]::OpenCompleted($resultPath,[Threading.CancellationToken]::None)
        Read-PcGuiFullResultPage $index $resultPath $Request.Page @($Request.Roots) $Request['Checked'] $Request['IsPartial'] $Request['Note']
    } finally {
        if ($index) { $index.Dispose() }
        $held.Dispose()
    }
}
