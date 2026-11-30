function Get-PcGuiLargestFiles {
    <#
    .SYNOPSIS
    Ranks large local files using filesystem metadata only.
    .DESCRIPTION
    Sources Explorer.ps1 for the common directory and redirection checks. Each open
    directory is processed in short slices so one large branch cannot monopolize the scan.
    The result counts names rather than unique disk allocations and may be partial.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [ValidateNotNullOrEmpty()] [string] $Path,
        [ValidateRange(1, 5000)] [int] $Top = 500,
        [ValidateRange(1, 10000000)] [int] $MaxEntries = 1200000,
        [ValidateRange(0, 512)] [int] $MaxDepth = 128,
        [ValidateRange(1, 300)] [int] $MaxSeconds = 60,
        [ValidateRange(1, 200000)] [int] $MaxPendingFolders = 65536,
        [scriptblock] $OnProgress
    )

    function Publish-PcLargestProgress([string] $CurrentPath) {
        if ($OnProgress) {
            & $OnProgress ([pscustomobject] @{
                Root = $root.FullName
                Checked = $checked
                Skipped = $skipped
                CurrentPath = $CurrentPath
            }) | Out-Null
        }
    }

    function Add-PcLargestFolder($Directory, [int] $Depth, $Lane) {
        if ($null -eq $Lane) { $Lane = [Collections.Generic.Queue[object]]::new() }
        if ($Lane.Count -eq 0) { $readyLanes.Enqueue($Lane) }
        $Lane.Enqueue(@{ Directory = $Directory; Depth = $Depth })
        $queueState.Pending++
    }

    if ($Path -match '^[a-z]:$') { $Path += '\' }
    if ($Path -notmatch '^[a-z]:[\\/]') { throw 'Укажи полный путь на локальном диске.' }
    $drive = [IO.DriveInfo]::new($Path.Substring(0, 1))
    if ($drive.DriveType -notin @([IO.DriveType]::Fixed, [IO.DriveType]::Removable) -or !$drive.IsReady) {
        throw 'Выбранный локальный диск недоступен.'
    }
    $root = Resolve-PcExplorerDirectory $Path
    if ($root.Root.FullName -ne $drive.RootDirectory.FullName) { throw 'Путь вышел за пределы выбранного диска.' }

    $compare = [Collections.Generic.Comparer[object]]::Create([Comparison[object]] {
        param($left, $right)
        $result = ([long] $right.Bytes).CompareTo([long] $left.Bytes)
        if ($result -eq 0) { $result = [StringComparer]::OrdinalIgnoreCase.Compare($left.Path, $right.Path) }
        if ($result -eq 0) { $result = [StringComparer]::Ordinal.Compare($left.Path, $right.Path) }
        return $result
    })
    $ranking = [Collections.Generic.SortedSet[object]]::new($compare)
    [long] $minimumRankedSize = 0
    [long] $checked = 0
    [long] $skipped = 0
    $timeLimited = $false
    $entryLimited = $false
    $depthLimited = $false
    $queueLimited = $false
    $clock = [Diagnostics.Stopwatch]::StartNew()
    $progressClock = [Diagnostics.Stopwatch]::StartNew()
    $readyLanes = [Collections.Generic.Queue[object]]::new()
    $queueState = @{ Pending = 0 }
    $openFolders = [Collections.Generic.Queue[object]]::new()
    Add-PcLargestFolder $root 0 $null
    $maxOpenFolders = 32
    $sliceSize = 128
    $active = $null
    $opening = $null

    Publish-PcLargestProgress $root.FullName
    try {
        while ($queueState.Pending -gt 0 -or $openFolders.Count -gt 0) {
            if ($clock.Elapsed.TotalSeconds -ge $MaxSeconds) { $timeLimited = $true; break }
            if ($queueState.Pending -gt 0 -and $openFolders.Count -lt $maxOpenFolders) {
                $lane = $readyLanes.Dequeue()
                $nextFolder = $lane.Dequeue()
                $queueState.Pending--
                if ($lane.Count -gt 0) { $readyLanes.Enqueue($lane) }
                try {
                    Assert-PcExplorerDirectory $nextFolder.Directory
                    $opening = $nextFolder.Directory.EnumerateFileSystemInfos().GetEnumerator()
                    $openFolders.Enqueue(@{
                        Directory = $nextFolder.Directory; Depth = $nextFolder.Depth
                        Enumerator = $opening; Started = $false; Lane = $lane
                    })
                    $opening = $null
                } catch [Management.Automation.PipelineStoppedException] { throw }
                catch {
                    if ($opening) { $opening.Dispose(); $opening = $null }
                    $skipped++
                }
            }
            if ($openFolders.Count -eq 0) { continue }
            $active = $openFolders.Dequeue()
            $keepOpen = $true
            try {
                if ($active.Started) { Assert-PcExplorerDirectory $active.Directory }
                $active.Started = $true
            } catch [Management.Automation.PipelineStoppedException] { throw }
            catch { $skipped++; $keepOpen = $false }

            for ($index = 0; $keepOpen -and $index -lt $sliceSize; $index++) {
                if ($index % 32 -eq 0 -and $clock.Elapsed.TotalSeconds -ge $MaxSeconds) {
                    $timeLimited = $true
                    break
                }
                try {
                    if (!$active.Enumerator.MoveNext()) { $keepOpen = $false; break }
                    $entry = $active.Enumerator.Current
                } catch [Management.Automation.PipelineStoppedException] { throw }
                catch { $skipped++; $keepOpen = $false; break }

                if ($checked -ge $MaxEntries) { $entryLimited = $true; break }
                $checked++
                try {
                    if ($entry.Attributes -band $script:PcExplorerRedirected) { $skipped++; continue }
                    if ($entry -is [IO.DirectoryInfo]) {
                        if ($active.Depth -ge $MaxDepth) { $skipped++; $depthLimited = $true; continue }
                        if ($queueState.Pending -ge $MaxPendingFolders) { $skipped++; $queueLimited = $true; continue }
                        if ($active.Depth -eq 0) { Add-PcLargestFolder $entry 1 $null }
                        else { Add-PcLargestFolder $entry ($active.Depth + 1) $active.Lane }
                        continue
                    }
                    [long] $size = $entry.Length
                    if ($ranking.Count -ge $Top -and $size -lt $minimumRankedSize) { continue }
                    $item = [pscustomobject] @{
                        Path = $entry.FullName; Bytes = $size; ModifiedUtc = $entry.LastWriteTimeUtc; GroupLabel = ''
                    }
                    if ($ranking.Count -lt $Top -or $compare.Compare($item, $ranking.Max) -lt 0) {
                        if ($ranking.Add($item) -and $ranking.Count -gt $Top) { [void] $ranking.Remove($ranking.Max) }
                        if ($ranking.Count -ge $Top) { $minimumRankedSize = $ranking.Max.Bytes }
                    }
                } catch [Management.Automation.PipelineStoppedException] { throw }
                catch { $skipped++ }
            }

            if ($timeLimited -or $entryLimited) { break }
            $progressPath = $active.Directory.FullName
            if ($keepOpen) { $openFolders.Enqueue($active) } else { $active.Enumerator.Dispose() }
            $active = $null
            if ($progressClock.ElapsedMilliseconds -ge 400) {
                Publish-PcLargestProgress $progressPath
                $progressClock.Restart()
            }
        }
    } finally {
        if ($opening) { $opening.Dispose() }
        if ($active) { $active.Enumerator.Dispose() }
        while ($openFolders.Count -gt 0) { $openFolders.Dequeue().Enumerator.Dispose() }
    }

    $isPartial = $skipped -gt 0 -or $timeLimited -or $entryLimited
    $notices = [Collections.Generic.List[string]]::new()
    if ($timeLimited) { $notices.Add(('Достигнут лимит времени ({0} с).' -f $MaxSeconds)) }
    if ($entryLimited) { $notices.Add(('Проверено предельное число объектов ({0:N0}).' -f $MaxEntries)) }
    if ($depthLimited -or $queueLimited) { $notices.Add('Достигнут предел глубины или числа ожидающих папок.') }
    if ($skipped -gt 0) { $notices.Add(('Пропущено объектов или ветвей: {0:N0}.' -f $skipped)) }
    Publish-PcLargestProgress $root.FullName
    return [pscustomobject] @{
        Root = $root.FullName; Items = @($ranking); Checked = $checked; Skipped = $skipped
        IsPartial = $isPartial; Notice = $notices -join ' '
    }
}
