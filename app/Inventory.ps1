function Get-PcDiskInventory {
    <#
    .SYNOPSIS
    Reads directory metadata and summarizes logical file sizes.
    .DESCRIPTION
    Directory counts and rankings exclude the selected root. The root has depth zero.
    A skipped branch, inaccessible entry, reparse point, or entry limit makes the result partial.
    Hard-linked files are measured by name. Logical sizes do not represent allocated disk space.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [ValidateNotNullOrEmpty()] [string] $Path,
        [ValidateRange(1, 1000)] [int] $Top = 25,
        [ValidateRange(0, 1024)] [int] $MaxDepth = 128,
        [ValidateRange(1, 2147483647)] [int] $MaxEntries = 250000,
        [scriptblock] $OnProgress
    )

    function Add-RankedInventoryItem {
        param(
            [System.Collections.Generic.SortedSet[object]] $Ranking,
            [object] $Item
        )

        if ($Ranking.Count -eq $Top -and $Ranking.Comparer.Compare($Item, $Ranking.Max) -ge 0) {
            return
        }
        if ($Ranking.Add($Item) -and $Ranking.Count -gt $Top) {
            [void] $Ranking.Remove($Ranking.Max)
        }
    }

    function Publish-InventoryProgress {
        param([string] $CurrentPath)

        & $OnProgress ([pscustomobject] @{
            Root = $root.FullName
            Entries = $entries
            Files = $files
            Directories = $directories
            Bytes = $bytes
            Skipped = $skipped
            CurrentPath = $CurrentPath
        }) | Out-Null
    }

    $provider = $null
    $drive = $null
    $resolved = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath(
        $Path, [ref] $provider, [ref] $drive
    )
    if ($provider.Name -ne 'FileSystem') {
        throw 'Choose a filesystem directory.'
    }
    $root = [IO.DirectoryInfo]::new($resolved)
    $ancestors = [Collections.Generic.Stack[string]]::new()
    for ($location = $root; $null -ne $location; $location = $location.Parent) {
        $ancestors.Push($location.FullName)
    }
    foreach ($ancestor in $ancestors) {
        $attributes = [IO.File]::GetAttributes($ancestor)
        if ($attributes -band [IO.FileAttributes]::ReparsePoint) {
            throw "The selected path traverses a reparse point: $ancestor"
        }
        if (-not ($attributes -band [IO.FileAttributes]::Directory)) {
            throw "The selected path is not a directory: $ancestor"
        }
    }

    $bySize = [Collections.Generic.Comparer[object]]::Create([Comparison[object]] {
        param($left, $right)
        $difference = ([long] $right.Bytes).CompareTo([long] $left.Bytes)
        if ($difference -eq 0) {
            $difference = [StringComparer]::OrdinalIgnoreCase.Compare($left.Path, $right.Path)
        }
        if ($difference -eq 0) {
            $difference = [StringComparer]::Ordinal.Compare($left.Path, $right.Path)
        }
        return $difference
    })
    $largestFiles = [Collections.Generic.SortedSet[object]]::new($bySize)
    $largestFolders = [Collections.Generic.SortedSet[object]]::new($bySize)
    $types = [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::OrdinalIgnoreCase)
    $frames = [Collections.Generic.Stack[object]]::new()
    $frames.Push([pscustomobject] @{
        Directory = $root
        Enumerator = $null
        Depth = 0
        Bytes = [long] 0
    })

    [long] $entries = 0
    [long] $files = 0
    [long] $directories = 0
    [long] $bytes = 0
    [long] $skipped = 0
    $limitReached = $false
    $progressTimer = [Diagnostics.Stopwatch]::StartNew()

    try {
        while ($frames.Count -gt 0) {
            $frame = $frames.Peek()
            $hasNext = $false
            if (-not $limitReached) {
                try {
                    if ($null -eq $frame.Enumerator) {
                        $attributes = [IO.File]::GetAttributes($frame.Directory.FullName)
                        if ($attributes -band [IO.FileAttributes]::ReparsePoint) {
                            throw 'The directory became a reparse point during the scan.'
                        }
                        $frame.Enumerator = $frame.Directory.EnumerateFileSystemInfos().GetEnumerator()
                    }
                    $hasNext = $frame.Enumerator.MoveNext()
                } catch {
                    $skipped++
                }
            }

            if (-not $hasNext -or $entries -eq $MaxEntries) {
                if ($hasNext) {
                    $limitReached = $true
                    $skipped++
                }
                [void] $frames.Pop()
                if ($null -ne $frame.Enumerator) {
                    ([IDisposable] $frame.Enumerator).Dispose()
                }
                if ($frames.Count -gt 0) {
                    Add-RankedInventoryItem $largestFolders ([pscustomobject] @{
                        Path = $frame.Directory.FullName
                        Bytes = $frame.Bytes
                    })
                    $frames.Peek().Bytes += $frame.Bytes
                }
                continue
            }

            $entry = $frame.Enumerator.Current
            $entries++
            if ($null -ne $OnProgress -and $entries % 128 -eq 0 -and $progressTimer.ElapsedMilliseconds -ge 300) {
                Publish-InventoryProgress $entry.FullName
                $progressTimer.Restart()
            }
            try {
                $attributes = $entry.Attributes
                if ($attributes -band [IO.FileAttributes]::ReparsePoint) {
                    $skipped++
                    continue
                }
                if ($attributes -band [IO.FileAttributes]::Directory) {
                    $directories++
                    if ($frame.Depth -eq $MaxDepth) {
                        $skipped++
                        continue
                    }
                    $frames.Push([pscustomobject] @{
                        Directory = $entry
                        Enumerator = $null
                        Depth = $frame.Depth + 1
                        Bytes = [long] 0
                    })
                    continue
                }
                $size = $entry.Length
                $modified = $entry.LastWriteTimeUtc
                $extension = $entry.Extension.ToLowerInvariant()
            } catch {
                $skipped++
                continue
            }

            $files++
            $bytes += $size
            $frame.Bytes += $size
            if (-not $types.ContainsKey($extension)) {
                $types.Add($extension, [pscustomobject] @{
                    Extension = $extension
                    Bytes = [long] 0
                    Files = [long] 0
                })
            }
            $fileType = $types[$extension]
            $fileType.Bytes += $size
            $fileType.Files++
            if ($largestFiles.Count -lt $Top -or $size -ge $largestFiles.Max.Bytes) {
                Add-RankedInventoryItem $largestFiles ([pscustomobject] @{
                    Path = $entry.FullName
                    Bytes = $size
                    ModifiedUtc = $modified
                })
            }
        }
    } finally {
        while ($frames.Count -gt 0) {
            $enumerator = $frames.Pop().Enumerator
            if ($null -ne $enumerator) {
                ([IDisposable] $enumerator).Dispose()
            }
        }
    }

    if ($null -ne $OnProgress) {
        Publish-InventoryProgress $root.FullName
    }
    [pscustomobject] @{
        Root = $root.FullName
        Files = $files
        Directories = $directories
        Bytes = $bytes
        Skipped = $skipped
        IsPartial = $skipped -gt 0
        LargestFiles = @($largestFiles)
        LargestFolders = @($largestFolders)
        FileTypes = @($types.Values | Sort-Object @{ Expression = 'Bytes'; Descending = $true }, Extension)
    }
}
