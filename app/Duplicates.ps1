function Get-PcDuplicates {
    [CmdletBinding(DefaultParameterSetName='Single')]
    param(
        [Parameter(Mandatory, Position=0, ParameterSetName='Single')][ValidateNotNullOrEmpty()][string]$Path,
        [Parameter(Mandatory, ParameterSetName='Multiple')][ValidateCount(1, 32)][ValidateNotNullOrEmpty()][string[]]$Paths,
        [ValidateRange(1, 1200000)][int]$MaxEntries = 60000,
        [ValidateRange(1, 68719476736)][long]$MinBytes = 1MB,
        [ValidateRange(1, 68719476736)][long]$MaxHashBytes = 8GB,
        [ValidateRange(1, 600)][int]$MaxScanSeconds = 40,
        [ValidateRange(1, 600)][int]$MaxHashSeconds = 45,
        [scriptblock]$OnProgress,
        [Threading.CancellationToken]$Cancellation = [Threading.CancellationToken]::None
    )

    $ErrorActionPreference = 'Stop'
    $requested = @(if ($PSCmdlet.ParameterSetName -eq 'Multiple') { $Paths } else { $Path })
    $requestedDrives = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    if ($requested.Count -gt 1) {
        foreach ($inputPath in $requested) {
            $drivePath = $inputPath
            if ($drivePath -notmatch '^[a-z]:') {
                try { $drivePath = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($inputPath) }
                catch { continue }
            }
            if ($drivePath -match '^[a-z]:') { [void]$requestedDrives.Add($drivePath.Substring(0,2)) }
        }
    }
    $allowUnavailable = $requestedDrives.Count -gt 1
    $blocked = 0x441400 # ReparsePoint, Offline, RecallOnOpen, RecallOnDataAccess
    $scopes = [Collections.Generic.List[object]]::new()
    $failedRoots = [Collections.Generic.List[object]]::new()
    $bySize = [Collections.Generic.Dictionary[long,Collections.Generic.List[string]]]::new()
    $matchedSizes = [Collections.Generic.List[long]]::new()
    $groups = [Collections.Generic.List[object]]::new()
    $timer = [Diagnostics.Stopwatch]::StartNew()
    $scanMilliseconds = [long]$MaxScanSeconds * 1000
    $hashMilliseconds = [long]$MaxHashSeconds * 1000
    $progressClock = [Diagnostics.Stopwatch]::StartNew()
    [int]$entries = 0
    [int]$filesChecked = 0
    [long]$reservedBytes = 0
    [int]$skipped = 0
    $scanLimited = $false
    $hashLimited = $false

    function Assert-PcDuplicateAncestors([string]$Folder) {
        $ancestors = [Collections.Generic.Stack[string]]::new()
        for ($directory = [IO.DirectoryInfo]::new($Folder); $directory; $directory = $directory.Parent) {
            $ancestors.Push($directory.FullName)
        }
        foreach ($ancestor in $ancestors) {
            if ([int][IO.File]::GetAttributes($ancestor) -band $blocked) {
                throw ('Облачная папка или ссылка исключена из поиска: {0}' -f $ancestor)
            }
        }
    }

    function Test-PcDuplicateCoverage($Outer, $Inner) {
        return $Outer.VolumeId -eq $Inner.VolumeId -and (
            $Outer.Relative -ceq $Inner.Relative -or !$Outer.Relative -or
            $Inner.Relative.StartsWith($Outer.Relative + '\', [StringComparison]::Ordinal))
    }

    function Set-PcDuplicateScopeUnavailable($Scope, [string]$Problem) {
        if (!$allowUnavailable) { throw $Problem }
        if (!$Scope.Failed) {
            $Scope.Failed = $true
            $failedRoots.Add([pscustomobject]@{ Path=$Scope.Root; Problem=$Problem })
        }
    }

    function Publish-PcDuplicateProgress([string]$Phase, [string]$CurrentPath, [switch]$Force) {
        if ($OnProgress -and ($Force -or $progressClock.ElapsedMilliseconds -ge 300)) {
            & $OnProgress ([pscustomobject]@{ Phase=$Phase; Root=$primaryRoot; Roots=$roots; CurrentPath=$CurrentPath
                Checked=$entries; FilesChecked=$filesChecked; HashBytes=$reservedBytes; Skipped=$skipped }) | Out-Null
            $progressClock.Restart()
        }
    }

    try {
        foreach ($inputPath in $requested) {
            $Cancellation.ThrowIfCancellationRequested()
            $held = $null
            try {
                $provider = $null
                $drive = $null
                $resolved = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($inputPath, [ref]$provider, [ref]$drive)
                if ($provider.Name -ne 'FileSystem' -or -not [PcCleaner5.Native]::FixedNtfs($resolved)) {
                    throw 'Для поиска дубликатов выбери папку на локальном несъёмном томе NTFS.'
                }
                $root = [PcCleaner5.Native]::LocalPath($resolved)
                $driveRoot = [IO.Path]::GetPathRoot($root)
                $id = [PcCleaner6Volumes.VolumeApi]::GetVolumeId($driveRoot)
                if (!$id) { throw 'Не удалось подтвердить том Windows.' }
                Assert-PcDuplicateAncestors $root
                $held = [PcCleaner5.Native]::HoldDirectory($root)
                $scope = [pscustomobject]@{
                    Root=$root; Drive=$driveRoot; Relative=$root.Substring($driveRoot.Length); VolumeId=$id
                    Prefix=$root.TrimEnd('\') + '\'; Hold=$held; Failed=$false
                    Pending=[Collections.Generic.Queue[string]]::new(); Active=$null
                }
                $scope.Pending.Enqueue($root)
                $covered = $false
                foreach ($existing in $scopes.ToArray()) {
                    if (Test-PcDuplicateCoverage $existing $scope) { $covered = $true; break }
                    if (Test-PcDuplicateCoverage $scope $existing) {
                        [void]$scopes.Remove($existing)
                        $existing.Hold.Dispose()
                    }
                }
                if (!$covered) { $scopes.Add($scope); $held = $null }
            } catch [Management.Automation.PipelineStoppedException] { throw }
            catch {
                $Cancellation.ThrowIfCancellationRequested()
                if (!$allowUnavailable) { throw }
                $failedRoots.Add([pscustomobject]@{ Path=$inputPath; Problem=$_.Exception.GetBaseException().Message })
            } finally { if ($held) { $held.Dispose() } }
        }

        $roots = [string[]]@($scopes.ToArray() | ForEach-Object Root)
        $primaryRoot = if ($roots.Count) { $roots[0] } else { $requested[0] }
        $scanLanes = [Collections.Generic.Queue[object]]::new()
        $scopesByDrive = @{}
        $scanSlice = 128
        if ($scopes.Count -gt 1) {
            $scanSlice = [Math]::Max(1, [Math]::Min($scanSlice, [int][Math]::Floor($MaxEntries / ($scopes.Count * 2))))
        }
        foreach ($scope in $scopes) {
            $scanLanes.Enqueue($scope)
            if (!$scopesByDrive.ContainsKey($scope.Drive)) { $scopesByDrive[$scope.Drive] = [Collections.Generic.List[object]]::new() }
            $scopesByDrive[$scope.Drive].Add($scope)
        }

        Publish-PcDuplicateProgress 'Scan' $primaryRoot -Force
        while ($scanLanes.Count -gt 0 -and !$scanLimited) {
            $Cancellation.ThrowIfCancellationRequested()
            if ($timer.ElapsedMilliseconds -ge $scanMilliseconds) { $scanLimited = $true; break }
            $scope = $scanLanes.Dequeue()
            if ($null -eq $scope.Active) {
                $folder = $scope.Pending.Dequeue()
                if ([PcCleaner6Volumes.VolumeApi]::GetVolumeId($scope.Drive) -ne $scope.VolumeId) {
                    Set-PcDuplicateScopeUnavailable $scope 'Диск отключён или заменён во время поиска.'
                    continue
                }
                $held = $null
                try {
                    $held = [PcCleaner5.Native]::HoldDirectory($folder)
                    if ([int][IO.File]::GetAttributes($folder) -band $blocked) {
                        throw 'Облачная папка или ссылка исключена из поиска.'
                    }
                    $scope.Active = [pscustomobject]@{
                        Folder=$folder; Held=$held
                        Enumerator=[IO.DirectoryInfo]::new($folder).EnumerateFileSystemInfos().GetEnumerator()
                    }
                    $held = $null
                } catch [Management.Automation.PipelineStoppedException] { throw }
                catch {
                    $Cancellation.ThrowIfCancellationRequested()
                    if ($folder -ceq $scope.Root) { Set-PcDuplicateScopeUnavailable $scope $_.Exception.GetBaseException().Message }
                    else { $skipped++ }
                } finally { if ($held) { $held.Dispose() } }
            }
            $active = $scope.Active
            if ($active) {
                $finished = $false
                for ($slice = 0; $slice -lt $scanSlice; $slice++) {
                    if ($timer.ElapsedMilliseconds -ge $scanMilliseconds) { $scanLimited = $true; break }
                    try {
                        if (!$active.Enumerator.MoveNext()) { $finished = $true; break }
                        $entry = $active.Enumerator.Current
                    } catch [Management.Automation.PipelineStoppedException] { throw }
                    catch {
                        $Cancellation.ThrowIfCancellationRequested()
                        if ($active.Folder -ceq $scope.Root) { Set-PcDuplicateScopeUnavailable $scope $_.Exception.GetBaseException().Message }
                        else { $skipped++ }
                        $finished = $true
                        break
                    }
                    if ($entries -ge $MaxEntries) { $scanLimited = $true; break }
                    $entries++
                    try {
                        $attributes = [int]$entry.Attributes
                        if ($attributes -band $blocked) {
                            $skipped++
                        } elseif ($attributes -band 0x10) {
                            $scope.Pending.Enqueue($entry.FullName)
                        } elseif ($entry.Length -ge $MinBytes) {
                            [long]$size = $entry.Length
                            if (!$bySize.ContainsKey($size)) { $bySize.Add($size, [Collections.Generic.List[string]]::new()) }
                            $sizeBucket = $bySize[$size]
                            $sizeBucket.Add($entry.FullName)
                            if ($sizeBucket.Count -eq 2) { $matchedSizes.Add($size) }
                        }
                    } catch [Management.Automation.PipelineStoppedException] { throw }
                    catch { $skipped++ }
                }
                if ($finished) {
                    try { $active.Enumerator.Dispose() } finally { $active.Held.Dispose(); $scope.Active = $null }
                }
                Publish-PcDuplicateProgress 'Scan' $active.Folder
            }
            if (!$scope.Failed -and ($scope.Active -or $scope.Pending.Count -gt 0)) { $scanLanes.Enqueue($scope) }
        }

        # Closing scan cursors leaves only pinned roots while the shared index is hashed.
        foreach ($scope in $scopes) {
            if ($scope.Active) {
                try { $scope.Active.Enumerator.Dispose() } finally { $scope.Active.Held.Dispose(); $scope.Active = $null }
            }
            $scope.Pending.Clear()
        }

        $timer.Restart()
        Publish-PcDuplicateProgress 'Hash' $primaryRoot -Force
        $matchedSizes.Sort()
        for ($sizeIndex = $matchedSizes.Count - 1; $sizeIndex -ge 0; $sizeIndex--) {
            $Cancellation.ThrowIfCancellationRequested()
            $size = $matchedSizes[$sizeIndex]
            $candidates = $bySize[$size]
            if ($timer.ElapsedMilliseconds -ge $hashMilliseconds) { $hashLimited = $true; break }
            if ($size -gt [math]::Floor(($MaxHashBytes - $reservedBytes) / 2)) {
                $skipped += $candidates.Count
                $hashLimited = $true
                continue
            }

            # Hash candidates of the same length in root rotation as well as scanning in rotation.
            $byScope = [Collections.Generic.Dictionary[string,object]]::new([StringComparer]::Ordinal)
            $candidateLanes = [Collections.Generic.Queue[object]]::new()
            $remainingCandidates = 0
            foreach ($candidate in $candidates) {
                if ($timer.ElapsedMilliseconds -ge $hashMilliseconds) { $hashLimited = $true; break }
                if (($remainingCandidates % 256) -eq 0) { $Cancellation.ThrowIfCancellationRequested() }
                $candidateDrive = [IO.Path]::GetPathRoot($candidate)
                foreach ($scope in $scopesByDrive[$candidateDrive]) {
                    if ($scope.Failed -or !$candidate.StartsWith($scope.Prefix, [StringComparison]::Ordinal)) { continue }
                    if (!$byScope.ContainsKey($scope.Root)) {
                        $lane = [pscustomobject]@{ Scope=$scope; Files=[Collections.Generic.Queue[string]]::new() }
                        $byScope.Add($scope.Root, $lane)
                        $candidateLanes.Enqueue($lane)
                    }
                    $byScope[$scope.Root].Files.Enqueue($candidate)
                    $remainingCandidates++
                    break
                }
            }
            if ($remainingCandidates -lt 2) { continue }
            $byHash = [Collections.Generic.Dictionary[string,Collections.Generic.List[object]]]::new([StringComparer]::Ordinal)
            while ($candidateLanes.Count -gt 0) {
                $Cancellation.ThrowIfCancellationRequested()
                if ($timer.ElapsedMilliseconds -ge $hashMilliseconds) { $hashLimited = $true; break }
                if ($size -gt ($MaxHashBytes - $reservedBytes)) {
                    $skipped += $remainingCandidates
                    $hashLimited = $true
                    break
                }
                $lane = $candidateLanes.Dequeue()
                $scope = $lane.Scope
                $file = $lane.Files.Dequeue()
                $remainingCandidates--
                if ($lane.Files.Count -gt 0) { $candidateLanes.Enqueue($lane) }
                if ($scope.Failed) { continue }
                if ([PcCleaner6Volumes.VolumeApi]::GetVolumeId($scope.Drive) -ne $scope.VolumeId) {
                    Set-PcDuplicateScopeUnavailable $scope 'Диск отключён или заменён во время сравнения файлов.'
                    continue
                }
                $held = $null
                try {
                    $held = [PcCleaner5.Native]::HoldDirectory([IO.Path]::GetDirectoryName($file))
                    $stamp = [PcCleaner5.Native]::Inspect($file, $held)
                    if ($size -ne $stamp.Bytes) { $skipped++; continue }
                    $remaining = [int]($hashMilliseconds - $timer.ElapsedMilliseconds)
                    if ($remaining -le 0) { $hashLimited = $true; break }
                    $reservedBytes += $size
                    Publish-PcDuplicateProgress 'Hash' $file
                    $hash = [PcCleaner5.Native]::HashForDuplicate($file, $held, $stamp.Token, $stamp.Parent, $remaining, $Cancellation)
                    $filesChecked++
                    if (!$byHash.ContainsKey($hash)) { $byHash.Add($hash, [Collections.Generic.List[object]]::new()) }
                    $byHash[$hash].Add([pscustomobject]@{ Path=$file; Token=$stamp.Token; Parent=$stamp.Parent
                        ModifiedUtc=$stamp.WrittenUtc; Root=$scope.Root; VolumeId=$scope.VolumeId })
                } catch [Management.Automation.PipelineStoppedException] { throw }
                catch {
                    $Cancellation.ThrowIfCancellationRequested()
                    $skipped++
                } finally { if ($held) { $held.Dispose() } }
            }
            foreach ($files in $byHash.Values) {
                if ($files.Count -gt 1) {
                    $members = @($files.ToArray() | Sort-Object Path)
                    $groups.Add([pscustomobject]@{ BytesPerFile=[long]$size
                        Files=[string[]]@($members | ForEach-Object Path); Members=$members })
                }
            }
            if ($timer.ElapsedMilliseconds -ge $hashMilliseconds) { $hashLimited = $true; break }
        }
    } finally {
        foreach ($scope in $scopes) {
            try {
                if ($scope.Active) { try { $scope.Active.Enumerator.Dispose() } finally { $scope.Active.Held.Dispose() } }
            } finally { $scope.Hold.Dispose() }
        }
    }

    Publish-PcDuplicateProgress 'Hash' $primaryRoot -Force
    [pscustomobject]@{
        Root=$primaryRoot; Roots=$roots; FailedRoots=$failedRoots.ToArray()
        Groups=@($groups.ToArray() | Sort-Object @{Expression='BytesPerFile';Descending=$true}, @{Expression={$_.Files[0]}})
        FilesChecked=$filesChecked; EntriesChecked=$entries; HashBytes=$reservedBytes; Skipped=$skipped
        ScanLimited=$scanLimited; HashLimited=$hashLimited
        IsPartial=($scanLimited -or $hashLimited -or $skipped -gt 0 -or $failedRoots.Count -gt 0)
    }
}
