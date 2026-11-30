function Get-PcFullDuplicateSearch {
    <#
    .SYNOPSIS
    Indexes and hashes duplicates in the selected local NTFS folders without scan quotas.
    .DESCRIPTION
    The caller supplies an empty native DuplicateIndex and owns its lifetime and scratch folder.
    The result carries counters and the volume map. Duplicate rows are paged from that index.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string[]]$Paths,
        [Parameter(Mandatory)]$Index,
        [Threading.CancellationToken]$Cancellation = [Threading.CancellationToken]::None,
        [scriptblock]$OnProgress,
        [string[]]$ExcludeDirectory = @(),
        [Collections.IDictionary]$ExpectedVolumeIds
    )

    $ErrorActionPreference = 'Stop'
    $Cancellation.ThrowIfCancellationRequested()
    if ($Index.CandidateCount -ne 0) { throw 'Для полного поиска нужен новый пустой индекс.' }
    $blockedDirectory = 0x441400 # ReparsePoint, Offline, RecallOnOpen, RecallOnDataAccess
    $blockedFile = $blockedDirectory -bor 0x4105 # Also ReadOnly, System, Temporary, Encrypted
    $excludedPaths = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($excluded in $ExcludeDirectory) {
        if ($excluded) { [void]$excludedPaths.Add([IO.Path]::GetFullPath($excluded).TrimEnd('\')) }
    }
    $rootRecords = [Collections.Generic.List[object]]::new()
    $failedRoots = [Collections.Generic.List[object]]::new()
    $volumeSlots = [Collections.Generic.List[object]]::new()
    $volumesById = [Collections.Generic.Dictionary[string,object]]::new([StringComparer]::OrdinalIgnoreCase)
    $clock = [Diagnostics.Stopwatch]::StartNew()
    [long]$checked = 0
    [long]$indexed = 0
    [long]$hashCandidates = 0
    [long]$processed = 0
    [long]$filesChecked = 0
    [long]$hashBytes = 0
    [long]$skipped = 0
    $hashActivity = @{ Path=''; Size=[long]0; Read=[long]0 }
    $heldParent = $null
    $heldPath = ''

    function Assert-PcFullInitialFolder([string]$Folder) {
        $ancestors = [Collections.Generic.Stack[string]]::new()
        for ($directory = [IO.DirectoryInfo]::new($Folder); $directory; $directory = $directory.Parent) {
            $ancestors.Push($directory.FullName)
        }
        foreach ($ancestor in $ancestors) {
            $attributes = [int][IO.File]::GetAttributes($ancestor)
            if (($attributes -band $blockedDirectory) -or !($attributes -band 0x10)) {
                throw ('Недоступная папка, ссылка или облачный путь: {0}' -f $ancestor)
            }
        }
    }

    function Test-PcFullRootIncludes($Outer, $Inner) {
        $Outer.VolumeId -eq $Inner.VolumeId -and
            ($Outer.Relative -ceq $Inner.Relative -or !$Outer.Relative -or
             $Inner.Relative.StartsWith($Outer.Relative + '\',[StringComparison]::Ordinal))
    }

    function Mark-PcFullRootUnavailable($RootRecord,[string]$Problem) {
        if (!$RootRecord.Failed) {
            $RootRecord.Failed = $true
            $failedRoots.Add([pscustomobject]@{ Path=$RootRecord.Path; Problem=$Problem })
        }
    }

    function Close-PcFullScanFrame($Frame) {
        try { if ($Frame.Enumerator) { $Frame.Enumerator.Dispose() } }
        finally { if ($Frame.Hold) { $Frame.Hold.Dispose() } }
    }

    function Publish-PcFullProgress([string]$Phase,[string]$CurrentPath,[switch]$Force) {
        if ($OnProgress -and ($Force -or $clock.ElapsedMilliseconds -ge 300)) {
            & $OnProgress ([pscustomobject]@{
                Phase=$Phase; Root=$primaryRoot; Roots=$roots; CurrentPath=$CurrentPath
                Checked=$checked; Candidates=$indexed; HashCandidates=$hashCandidates; Processed=$processed
                FilesChecked=$filesChecked; HashBytes=($hashBytes + $hashActivity.Read); Skipped=$skipped
                CurrentFileBytes=$hashActivity.Read; CurrentFileSize=$hashActivity.Size
            }) | Out-Null
            $clock.Restart()
        }
    }

    try {
        foreach ($inputPath in $Paths) {
            $Cancellation.ThrowIfCancellationRequested()
            $hold = $null
            try {
                $provider = $null
                $drive = $null
                $resolved = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($inputPath,[ref]$provider,[ref]$drive)
                if ($provider.Name -ne 'FileSystem' -or ![PcCleaner5.Native]::FixedNtfs($resolved)) {
                    throw 'Для полного поиска выбери папку на локальном несъёмном томе NTFS.'
                }
                $rootPath = [PcCleaner5.Native]::LocalPath($resolved)
                foreach ($excluded in $excludedPaths) {
                    if ($rootPath.TrimEnd('\') -eq $excluded -or
                        $rootPath.StartsWith($excluded + '\',[StringComparison]::OrdinalIgnoreCase)) {
                        throw 'Служебная папка индекса не участвует в поиске.'
                    }
                }
                $drivePath = [IO.Path]::GetPathRoot($rootPath)
                $volumeId = [PcCleaner6Volumes.VolumeApi]::GetVolumeId($drivePath)
                if (!$volumeId) { throw 'Не удалось подтвердить том Windows.' }
                if ($null -ne $ExpectedVolumeIds -and [string]$ExpectedVolumeIds[$drivePath] -ne $volumeId) {
                    throw 'Диск отключён или заменён после выбора области поиска.'
                }
                Assert-PcFullInitialFolder $rootPath
                $hold = [PcCleaner5.Native]::HoldDirectory($rootPath)
                $record = [pscustomobject]@{
                    Path=$rootPath; Drive=$drivePath; VolumeId=$volumeId; Relative=$rootPath.Substring($drivePath.Length)
                    Prefix=$rootPath.TrimEnd('\') + '\'; Hold=$hold; Failed=$false; Scope=-1
                    Frames=[Collections.Generic.Stack[object]]::new()
                }
                $covered = $false
                foreach ($existing in $rootRecords.ToArray()) {
                    if (Test-PcFullRootIncludes $existing $record) { $covered=$true; break }
                    if (Test-PcFullRootIncludes $record $existing) {
                        [void]$rootRecords.Remove($existing)
                        $existing.Hold.Dispose()
                    }
                }
                if (!$covered) { $rootRecords.Add($record); $hold=$null }
            } catch [Management.Automation.PipelineStoppedException] { throw }
            catch {
                $Cancellation.ThrowIfCancellationRequested()
                if ($Paths.Count -eq 1) { throw }
                $failedRoots.Add([pscustomobject]@{ Path=$inputPath; Problem=$_.Exception.GetBaseException().Message })
            } finally { if ($hold) { $hold.Dispose() } }
        }

        $roots = [string[]]@($rootRecords.ToArray() | ForEach-Object Path)
        $primaryRoot = if ($roots.Count) { $roots[0] } else { $Paths[0] }
        $scanLanes = [Collections.Generic.Queue[object]]::new()
        foreach ($record in $rootRecords) {
            if (!$volumesById.ContainsKey($record.VolumeId)) {
                $slot = [pscustomobject]@{
                    Id=$volumeSlots.Count; Drive=$record.Drive; VolumeId=$record.VolumeId
                    Records=[Collections.Generic.List[object]]::new()
                }
                $volumeSlots.Add($slot)
                $volumesById.Add($record.VolumeId,$slot)
            }
            $slot = $volumesById[$record.VolumeId]
            $slot.Records.Add($record)
            $record.Scope = $slot.Id
            $record.Frames.Push(@{ Path=$record.Path; Enumerator=$null; Hold=$null })
            $scanLanes.Enqueue($record)
        }

        Publish-PcFullProgress 'Scan' $primaryRoot -Force
        while ($scanLanes.Count -gt 0) {
            $Cancellation.ThrowIfCancellationRequested()
            $record = $scanLanes.Dequeue()
            if ([PcCleaner6Volumes.VolumeApi]::GetVolumeId($record.Drive) -ne $record.VolumeId) {
                Mark-PcFullRootUnavailable $record 'Диск отключён или заменён во время поиска.'
                while ($record.Frames.Count -gt 0) { Close-PcFullScanFrame $record.Frames.Pop() }
                continue
            }

            # A root takes one short turn. Each stack holds only the active ancestry for that root.
            $lastFolder = $record.Path
            for ($step=0; $step -lt 512 -and $record.Frames.Count -gt 0; $step++) {
                if (($step -band 127) -eq 0) { $Cancellation.ThrowIfCancellationRequested() }
                $frame = $record.Frames.Peek()
                $lastFolder = $frame.Path
                try {
                    if (!$frame.Enumerator) {
                        if ([int][IO.File]::GetAttributes($frame.Path) -band $blockedDirectory) {
                            throw 'Ссылка или облачная папка исключена из поиска.'
                        }
                        if ($frame.Path -cne $record.Path) { $frame.Hold = [PcCleaner5.Native]::HoldDirectory($frame.Path) }
                        $frame.Enumerator = [IO.DirectoryInfo]::new($frame.Path).EnumerateFileSystemInfos().GetEnumerator()
                    }
                    $hasEntry = $frame.Enumerator.MoveNext()
                } catch [Management.Automation.PipelineStoppedException] { throw }
                catch {
                    $Cancellation.ThrowIfCancellationRequested()
                    if ($frame.Path -ceq $record.Path) { Mark-PcFullRootUnavailable $record $_.Exception.GetBaseException().Message }
                    else { $skipped++ }
                    $hasEntry = $false
                }
                if (!$hasEntry) { Close-PcFullScanFrame $record.Frames.Pop(); continue }

                $entry = $frame.Enumerator.Current
                $checked++
                try {
                    [int]$attributes = $entry.Attributes
                    if (($attributes -band 0x10) -and $excludedPaths.Count -gt 0 -and $excludedPaths.Contains($entry.FullName)) { continue }
                    if ($attributes -band $blockedDirectory) { $skipped++; continue }
                    if ($attributes -band 0x10) {
                        $record.Frames.Push(@{ Path=$entry.FullName; Enumerator=$null; Hold=$null })
                        continue
                    }
                    if ($attributes -band $blockedFile) { $skipped++; continue }
                    [long]$size = $entry.Length
                } catch [Management.Automation.PipelineStoppedException] { throw }
                catch { $skipped++; continue }
                if ($Index.AddCandidate($size,$entry.FullName,$record.Scope)) { $indexed++ }
            }
            if ($record.Frames.Count -gt 0) { $scanLanes.Enqueue($record) }
            Publish-PcFullProgress 'Scan' $lastFolder
        }

        $Cancellation.ThrowIfCancellationRequested()
        Publish-PcFullProgress 'Index' $primaryRoot -Force
        $Index.CompleteDiscovery()
        $hashCandidates = $Index.HashCandidateCount
        $Cancellation.ThrowIfCancellationRequested()
        Publish-PcFullProgress 'Hash' $primaryRoot -Force
        $readProgress = [Action[long]]{
            param([long]$Read)
            $hashActivity.Read = $Read
            Publish-PcFullProgress 'Hash' $hashActivity.Path
        }
        foreach ($candidate in $Index.QueryCandidates()) {
            $Cancellation.ThrowIfCancellationRequested()
            $processed++
            $filePath = $candidate.Path
            $scopeId = [int]$candidate.Scope
            if ($scopeId -lt 0 -or $scopeId -ge $volumeSlots.Count) { throw 'Индекс содержит неизвестный том поиска.' }
            $slot = $volumeSlots[$scopeId]
            $activeRoot = $null
            foreach ($record in $slot.Records) {
                if ($filePath.StartsWith($record.Prefix,[StringComparison]::Ordinal)) { $activeRoot = $record; break }
            }
            if (!$activeRoot) { throw 'В индексе обнаружен путь за пределами поиска.' }
            if ($activeRoot.Failed) { $skipped++; continue }

            $folder = [IO.Path]::GetDirectoryName($filePath)
            $hashActivity.Path = $filePath
            $hashActivity.Size = [long]$candidate.Bytes
            $hashActivity.Read = [long]0
            try {
                if ($heldPath -cne $folder) {
                    if ($heldParent) { $heldParent.Dispose(); $heldParent=$null; $heldPath='' }
                    if ([PcCleaner6Volumes.VolumeApi]::GetVolumeId($activeRoot.Drive) -ne $activeRoot.VolumeId) {
                        Mark-PcFullRootUnavailable $activeRoot 'Диск отключён или заменён во время сравнения файлов.'
                        $skipped++
                        continue
                    }
                    $heldParent = [PcCleaner5.Native]::HoldDirectory($folder)
                    $heldPath = $folder
                }
                $stamp = [PcCleaner5.Native]::Inspect($filePath,$heldParent)
                if ($stamp.Bytes -ne $candidate.Bytes) { $skipped++; continue }
                $callback = if ($stamp.Bytes -ge 16MB) { $readProgress } else { $null }
                $digest = [PcCleaner5.Native]::HashForDuplicate($filePath,$heldParent,$stamp.Token,$stamp.Parent,0,$Cancellation,$callback)
                $hashActivity.Read = [long]$stamp.Bytes
                $filesChecked++
            } catch [Management.Automation.PipelineStoppedException] { throw }
            catch {
                $Cancellation.ThrowIfCancellationRequested()
                if ($heldParent) { $heldParent.Dispose(); $heldParent=$null; $heldPath='' }
                $skipped++
                continue
            } finally {
                $hashBytes += $hashActivity.Read
                $hashActivity.Read = [long]0
                $hashActivity.Size = [long]0
            }

            $Index.AddHashed($stamp.Bytes,$digest,$filePath,$scopeId,$stamp.Token,$stamp.Parent,$stamp.WrittenUtc.Ticks)
            Publish-PcFullProgress 'Hash' $filePath
        }
        if ($heldParent) { $heldParent.Dispose(); $heldParent=$null }
        $Cancellation.ThrowIfCancellationRequested()
        Publish-PcFullProgress 'Results' $primaryRoot -Force
        $Index.CompleteHashes()
        $Cancellation.ThrowIfCancellationRequested()
    } finally {
        try { if ($heldParent) { $heldParent.Dispose() } }
        finally {
            foreach ($record in $rootRecords) {
                try { while ($record.Frames.Count -gt 0) { Close-PcFullScanFrame $record.Frames.Pop() } }
                finally { $record.Hold.Dispose() }
            }
        }
    }

    Publish-PcFullProgress 'Results' $primaryRoot -Force
    $scopes = @(foreach ($slot in $volumeSlots) {
        [pscustomobject]@{ Id=$slot.Id; Drive=$slot.Drive; VolumeId=$slot.VolumeId
            Roots=[string[]]@($slot.Records.ToArray() | ForEach-Object Path) }
    })
    return [pscustomobject]@{
        Root=$primaryRoot; Roots=$roots; FailedRoots=$failedRoots.ToArray(); Scopes=$scopes
        EntriesChecked=$checked; CandidateCount=$indexed; HashCandidateCount=$hashCandidates
        FilesChecked=$filesChecked; HashBytes=$hashBytes; Skipped=$skipped
        GroupCount=$Index.GroupCount; ResultCount=$Index.ResultCount; CrossVolumeGroupCount=$Index.CrossVolumeGroupCount
        PotentialBytes=$Index.PotentialBytes; IsPartial=($skipped -gt 0 -or $failedRoots.Count -gt 0)
    }
}
