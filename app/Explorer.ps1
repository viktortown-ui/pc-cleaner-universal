$script:PcExplorerRedirected = 0x441400 # ReparsePoint, Offline, RecallOnOpen, RecallOnDataAccess

function Assert-PcExplorerDirectory([IO.DirectoryInfo] $Directory) {
    $ancestors = [Collections.Generic.Stack[string]]::new()
    for ($location = $Directory; $null -ne $location; $location = $location.Parent) {
        $ancestors.Push($location.FullName)
    }
    foreach ($ancestor in $ancestors) {
        $attributes = [IO.File]::GetAttributes($ancestor)
        if ($attributes -band $script:PcExplorerRedirected) {
            throw "Путь проходит через ссылку, точку подключения или облачную папку: $ancestor"
        }
        if (-not ($attributes -band [IO.FileAttributes]::Directory)) {
            throw "Указанный путь должен вести к папке: $ancestor"
        }
    }
}

function Resolve-PcExplorerDirectory([string] $Path) {
    $provider = $null
    $drive = $null
    $resolved = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath(
        $Path, [ref] $provider, [ref] $drive
    )
    if ($provider.Name -ne 'FileSystem') { throw 'Укажи путь к папке или диску.' }
    $directory = [IO.DirectoryInfo]::new($resolved)
    Assert-PcExplorerDirectory $directory
    return $directory
}

function Get-PcFolderBreakdown {
    <#
    .SYNOPSIS
    Summarizes immediate children and their contents without reading file data.
    .DESCRIPTION
    Files and directories are counted by name. The chosen directory is excluded.
    The count of child folders inside each row excludes the folder itself.
    Logical bytes and counts are lower bounds when the report or row is partial.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [ValidateNotNullOrEmpty()] [string] $Path,
        [ValidateRange(1, 1000000)] [int] $MaxEntries = 250000,
        [ValidateRange(1, 100000)] [int] $MaxChildren = 12000,
        [ValidateRange(0, 256)] [int] $MaxDepth = 80,
        [ValidateRange(1, 300)] [int] $MaxSeconds = 25,
        [scriptblock] $OnProgress
    )

    function Publish-PcExplorerProgress([string] $CurrentPath) {
        if ($OnProgress) {
            & $OnProgress ([pscustomobject] @{
                Root = $root.FullName
                CurrentPath = $CurrentPath
                Checked = $scan.Checked
                MaxEntries = $MaxEntries
            }) | Out-Null
        }
    }

    function Read-PcExplorerBranch($Row) {
        $frames = [Collections.Generic.Stack[object]]::new()
        $frames.Push(@{ Directory = [IO.DirectoryInfo]::new($Row.Path); Depth = 1; Enumerator = $null })
        try {
            while ($frames.Count -gt 0) {
                $frame = $frames.Peek()
                if ($clock.Elapsed.TotalSeconds -ge $MaxSeconds) {
                    $scan.Limited = $true
                    $Row.Status = 'Limited'
                    $Row.Skipped++
                    break
                }
                $hasNext = $false
                try {
                    if ($null -eq $frame.Enumerator) {
                        Assert-PcExplorerDirectory $frame.Directory
                        $frame.Enumerator = $frame.Directory.EnumerateFileSystemInfos().GetEnumerator()
                    }
                    $hasNext = $frame.Enumerator.MoveNext()
                    if ($frame.Depth -eq 1) { $Row.HasSize = $true }
                } catch {
                    $Row.Skipped++
                }
                if (-not $hasNext) {
                    [void] $frames.Pop()
                    if ($null -ne $frame.Enumerator) { $frame.Enumerator.Dispose() }
                    continue
                }
                if ($scan.Checked -ge $MaxEntries) {
                    $scan.Limited = $true
                    $Row.Status = 'Limited'
                    $Row.Skipped++
                    break
                }

                $entry = $frame.Enumerator.Current
                $scan.Checked++
                if ($scan.Checked % 512 -eq 0) { Publish-PcExplorerProgress $entry.FullName }
                try {
                    $attributes = $entry.Attributes
                    if ($attributes -band $script:PcExplorerRedirected) {
                        $Row.Skipped++
                    } elseif ($entry -is [IO.DirectoryInfo]) {
                        $Row.Directories++
                        if ($frame.Depth -lt $MaxDepth) {
                            $frames.Push(@{ Directory = $entry; Depth = $frame.Depth + 1; Enumerator = $null })
                        } else {
                            $Row.Skipped++
                        }
                    } else {
                        $Row.Bytes += $entry.Length
                        $Row.Files++
                    }
                } catch {
                    $Row.Skipped++
                }
            }
        } finally {
            while ($frames.Count -gt 0) {
                $enumerator = $frames.Pop().Enumerator
                if ($null -ne $enumerator) { $enumerator.Dispose() }
            }
        }
        if ($Row.Status -eq 'Pending') {
            $Row.Status = if ($Row.Skipped -eq 0) { 'Complete' } elseif ($Row.HasSize) { 'Partial' } else { 'Unavailable' }
        }
    }

    $clock = [Diagnostics.Stopwatch]::StartNew()
    $root = Resolve-PcExplorerDirectory $Path
    $rows = [Collections.Generic.List[object]]::new()
    $scan = @{ Checked = 0; Limited = $false }
    $childListPartial = $false
    $listSkipped = 0
    Publish-PcExplorerProgress $root.FullName

    $children = $null
    try {
        Assert-PcExplorerDirectory $root
        $children = $root.EnumerateFileSystemInfos().GetEnumerator()
        while ($children.MoveNext()) {
            if ($scan.Checked -ge $MaxEntries -or $rows.Count -ge $MaxChildren -or $clock.Elapsed.TotalSeconds -ge $MaxSeconds) {
                $scan.Limited = $true
                $childListPartial = $true
                $listSkipped++
                break
            }
            $entry = $children.Current
            $scan.Checked++
            $kind = if ($entry -is [IO.DirectoryInfo]) { 'Directory' } else { 'File' }
            $row = [pscustomobject] @{
                Name = $entry.Name; Path = $entry.FullName; Kind = $kind
                Bytes = [long] 0; Files = [long] 0; Directories = [long] 0; Skipped = [long] 0
                Status = 'Pending'; HasSize = $false; CanEnter = $false; IsPartial = $false
            }
            try {
                if ($entry.Attributes -band $script:PcExplorerRedirected) {
                    $row.Status = 'Protected'
                    $row.Skipped++
                } elseif ($kind -eq 'Directory') {
                    $row.CanEnter = $true
                } else {
                    $row.Bytes = $entry.Length
                    $row.Files = 1
                    $row.HasSize = $true
                    $row.Status = 'Complete'
                }
            } catch {
                $row.Status = 'Unavailable'
                $row.Skipped++
            }
            $rows.Add($row)
        }
    } catch {
        $childListPartial = $true
        $listSkipped++
    } finally {
        if ($null -ne $children) { $children.Dispose() }
    }

    [long] $bytes = 0
    [long] $files = 0
    [long] $directories = 0
    [long] $skipped = $listSkipped
    foreach ($row in $rows) {
        if ($row.CanEnter) { $directories++ }
        if ($row.Status -eq 'Pending') {
            if ($MaxDepth -eq 0 -or $scan.Checked -ge $MaxEntries -or $clock.Elapsed.TotalSeconds -ge $MaxSeconds) {
                $scan.Limited = $true
                $row.Status = 'NotScanned'
                $row.Skipped++
            } else {
                Read-PcExplorerBranch $row
            }
        }
        $row.IsPartial = $row.Status -ne 'Complete'
        $bytes += $row.Bytes
        $files += $row.Files
        $directories += $row.Directories
        $skipped += $row.Skipped
    }
    Publish-PcExplorerProgress $root.FullName
    $parentPath = if ($root.Parent) { $root.Parent.FullName }
    [pscustomobject] @{
        Root = $root.FullName; DriveRoot = $root.Root.FullName; Up = $parentPath
        Bytes = $bytes; Files = $files; Directories = $directories; Skipped = $skipped
        Checked = $scan.Checked; IsPartial = $skipped -gt 0; IsLimited = $scan.Limited
        ChildListPartial = $childListPartial
        Rows = @($rows | Sort-Object @{ Expression = 'HasSize'; Descending = $true },
            @{ Expression = 'Bytes'; Descending = $true }, Name)
    }
}

function Format-PcExplorerSize([long] $Bytes) {
    if (Get-Command Format-PcSize -CommandType Function -ErrorAction SilentlyContinue) {
        return Format-PcSize $Bytes
    }
    if ($Bytes -ge 1GB) { return ('{0:N2} ГБ' -f ($Bytes / 1GB)) }
    if ($Bytes -ge 1MB) { return ('{0:N2} МБ' -f ($Bytes / 1MB)) }
    if ($Bytes -ge 1KB) { return ('{0:N1} КБ' -f ($Bytes / 1KB)) }
    return "$Bytes Б"
}

function Open-PcExplorerLocation([string] $Path, [switch] $SelectFile) {
    if ($SelectFile) {
        $parent = [IO.Path]::GetDirectoryName($Path)
        [void] (Resolve-PcExplorerDirectory $parent)
        $attributes = [IO.File]::GetAttributes($Path)
        if ($attributes -band ($script:PcExplorerRedirected -bor [IO.FileAttributes]::Directory)) {
            throw 'Файл недоступен для выделения в Проводнике.'
        }
        $argument = '/select,"{0}"' -f $Path
    } else {
        $folder = (Resolve-PcExplorerDirectory $Path).FullName
        $argument = if ($folder -match '^[a-z]:\\$') { $folder } else { '"{0}"' -f $folder.TrimEnd('\') }
    }
    $explorer = Join-Path ([Environment]::GetFolderPath('Windows')) 'explorer.exe'
    Start-Process -FilePath $explorer -ArgumentList $argument -WindowStyle Normal -ErrorAction Stop
}

function Show-PcFolderExplorer {
    [CmdletBinding()]
    param([Parameter(Mandatory)] [string] $Path)

    $report = $null
    $pageSize = 18
    $page = 0
    $statusText = @{
        Protected = 'ссылка или облачный объект'; Unavailable = 'нет доступа или объект исчез'
        Partial = 'частично'; Limited = 'достигнут лимит'; NotScanned = 'не измерено'; Complete = ''
    }
    while ($true) {
        if ($null -eq $report) {
            Write-Host ("Измеряю содержимое: $Path") -ForegroundColor Cyan
            try {
                $report = Get-PcFolderBreakdown -Path $Path -OnProgress {
                    param($state)
                    Write-Progress -Id 61 -Activity 'Просмотр папок' -Status ("Проверено объектов: {0:N0}" -f $state.Checked)
                }
            } catch {
                Write-Host $_.Exception.GetBaseException().Message -ForegroundColor Yellow
                return
            } finally {
                Write-Progress -Id 61 -Activity 'Просмотр папок' -Completed
            }
        }

        $pages = [Math]::Max(1, [int] [Math]::Ceiling($report.Rows.Count / $pageSize))
        $page = [Math]::Min($page, $pages - 1)
        Write-Host ("`n{0}" -f $report.Root) -ForegroundColor Cyan
        Write-Host ('{0} по размеру файлов. Файлов {1:N0}, вложенных папок {2:N0}.' -f
            (Format-PcExplorerSize $report.Bytes), $report.Files, $report.Directories)
        if ($report.IsPartial) {
            Write-Host 'Сумма частичная. Некоторые объекты или ветви пропущены.' -ForegroundColor Yellow
        }
        if ($report.ChildListPartial) {
            Write-Host 'Список прямых элементов также неполный.' -ForegroundColor Yellow
        }
        Write-Host ('Список {0}/{1}, элементов {2:N0}' -f ($page + 1), $pages, $report.Rows.Count)
        Write-Host ('{0,5}  {1,-5}  {2,13}  {3,8}  {4,7}  {5}' -f '№', 'Тип', 'Размер', 'Файлов', 'Папок', 'Имя')
        for ($index = $page * $pageSize; $index -lt [Math]::Min($report.Rows.Count, ($page + 1) * $pageSize); $index++) {
            $row = $report.Rows[$index]
            $size = if ($row.HasSize) { Format-PcExplorerSize $row.Bytes } else { '—' }
            if ($row.HasSize -and $row.IsPartial) { $size = '≥ ' + $size }
            $type = if ($row.Kind -eq 'Directory') { 'папка' } else { 'файл' }
            $state = $statusText[$row.Status]
            $name = if ($state) { '{0} [{1}]' -f $row.Name, $state } else { $row.Name }
            Write-Host ('{0,5}  {1,-5}  {2,13}  {3,8:N0}  {4,7:N0}  {5}' -f
                ($index + 1), $type, $size, $row.Files, $row.Directories, $name)
        }
        Write-Host 'Номер — войти в папку или показать путь файла. В — вверх. < и > — страницы.'
        Write-Host 'О — Проводник, К — копировать путь. Например, О 3 или К 3 для элемента. R — обновить. 0 — назад.'
        $choice = (Read-Host 'Что открыть').Trim()
        if ($choice -eq '0') { return }
        if ($choice -match '^(<|p)$') { $page = [Math]::Max(0, $page - 1); continue }
        if ($choice -match '^(>|n)$') { $page++; continue }
        if ($choice -match '^(в|u|\.\.)$') {
            if ($report.Up) { $Path = $report.Up; $report = $null; $page = 0 }
            continue
        }
        if ($choice -match '^(r|р)$') { $report = $null; $page = 0; continue }

        $command = ''
        $numberText = ''
        if ($choice -match '^([оoкkc])(?:\s+([0-9]+))?$') {
            $command = $Matches[1]
            if ($Matches.ContainsKey(2)) { $numberText = $Matches[2] }
        } elseif ($choice -match '^[0-9]+$') {
            $numberText = $choice
        } else {
            Write-Host 'Набери номер элемента или команду из подсказки.' -ForegroundColor Yellow
            continue
        }

        $row = $null
        if ($numberText) {
            $number = 0
            if (-not [int]::TryParse($numberText, [ref] $number) -or $number -lt 1 -or $number -gt $report.Rows.Count) {
                Write-Host 'Такого номера в списке нет.' -ForegroundColor Yellow
                continue
            }
            $row = $report.Rows[$number - 1]
        }
        $destination = if ($row) { $row.Path } else { $report.Root }
        try {
            if ($command -match '^[кkc]$') {
                Set-Clipboard -Value $destination -ErrorAction Stop
                Write-Host ("Путь скопирован: $destination") -ForegroundColor Green
            } elseif ($command -match '^[оo]$') {
                Open-PcExplorerLocation $destination -SelectFile:($row -and $row.Kind -eq 'File')
            } elseif ($row.CanEnter) {
                [void] (Resolve-PcExplorerDirectory $destination)
                $Path = $destination
                $report = $null
                $page = 0
            } else {
                Write-Host $destination -ForegroundColor Cyan
            }
        } catch {
            Write-Host ("$destination`n" + $_.Exception.GetBaseException().Message) -ForegroundColor Yellow
        }
    }
}
