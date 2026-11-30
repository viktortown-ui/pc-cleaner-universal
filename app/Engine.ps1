$script:PcLocal = [Environment]::GetFolderPath('LocalApplicationData')
$script:PcHomeStatePath = Join-Path $script:PcLocal 'PC_Cleaner_Universal_v6'
$script:PcStatePath = $script:PcHomeStatePath
$script:PcActiveVolumeId = ''
$script:PcFileMask = [IO.FileAttributes]'Directory, ReparsePoint, ReadOnly, System, Temporary, Offline, Encrypted'

function Test-PcSafeDirectory([string]$Path) {
    return [PcCleaner5.Native]::SafeDirectory($Path)
}

function Get-PcErrorText($Record) {
    return $Record.Exception.GetBaseException().Message
}

function Test-PcProcessActive($Rule) {
    if ($Rule.Processes.Count -eq 0) { return $false }
    return $null -ne (Get-Process -Name $Rule.Processes -ErrorAction SilentlyContinue | Select-Object -First 1)
}

function Test-PcPattern([string]$Name, [string[]]$Patterns) {
    foreach ($pattern in $Patterns) {
        if ($Name -like $pattern) { return $true }
    }
    return $false
}

function Get-PcRuleMap($Rules) {
    $map = @{}
    foreach ($rule in $Rules) { $map.Add($rule.Id, $rule) }
    return $map
}

function Test-PcRuleFile($Rule, [string]$Path) {
    try {
        $path = [PcCleaner5.Native]::LocalPath($Path)
        $prefix = [PcCleaner5.Native]::LocalPath($Rule.Root).TrimEnd('\') + '\'
        return $path.StartsWith($prefix, [StringComparison]::Ordinal) -and
            (!$Rule.TopLevelOnly -or [IO.Path]::GetDirectoryName($path).TrimEnd('\') -ceq $prefix.TrimEnd('\')) -and
            (Test-PcPattern ([IO.Path]::GetFileName($path)) $Rule.Patterns)
    } catch { return $false }
}

function New-PcCleanupPlan {
    param(
        [object[]]$Rules,
        $Volume,
        [ValidateRange(1,12000)][int]$MaxFiles = 12000,
        [ValidateRange(1,500000)][int]$MaxEntries = 220000,
        [ValidateRange(1,600)][int]$MaxSeconds = 120,
        [scriptblock]$OnProgress
    )
    $clock = [Diagnostics.Stopwatch]::StartNew()
    $now = [DateTime]::UtcNow
    $files = [Collections.Generic.List[object]]::new()
    $rows = [Collections.Generic.List[object]]::new()
    $seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    $volumes = @{}
    [long]$bytes = 0
    $entries = 0
    $limited = $false
    foreach ($rule in $Rules) {
        if ($clock.Elapsed.TotalSeconds -ge $MaxSeconds) { $limited = $true; break }
        $row = [pscustomobject]@{ Id = $rule.Id; Group = $rule.Group; Label = $rule.Label
            Root = $rule.Root; Days = $rule.MinAgeDays; Files = 0; Bytes = [long]0
            Skipped = 0; Recent = 0; State = 'Готово' }
        $rows.Add($row)
        if ($OnProgress) { $null = & $OnProgress $row.Label $entries }
        $root = $rule.Root
        $drive = [IO.Path]::GetPathRoot($root)
        if (!$volumes.ContainsKey($drive)) { $volumes[$drive] = [PcCleaner5.Native]::FixedNtfs($root) }
        if (($Volume -and $drive -ne $Volume.Root) -or !$volumes[$drive]) {
            $row.State = 'Нужен выбранный локальный том NTFS'
            continue
        }
        try { $null = [IO.File]::GetAttributes($root) }
        catch {
            $failure = $_.Exception.GetBaseException()
            if ($failure -is [IO.DirectoryNotFoundException] -or $failure -is [IO.FileNotFoundException]) {
                $row.State = 'Папка отсутствует'
            } else { $row.State = $failure.Message; $row.Skipped++ }
            continue
        }
        if (Test-PcProcessActive $rule) { $row.State = 'Приложение запущено'; continue }
        $threshold = $now.AddDays(-$rule.MinAgeDays)
        $pending = [Collections.Generic.Stack[object]]::new()
        $pending.Push(@{ Path = $root; Depth = 0 })
        while ($pending.Count -gt 0 -and !$limited) {
            if ($clock.Elapsed.TotalSeconds -ge $MaxSeconds) { $limited = $true; break }
            $node = $pending.Pop()
            $held = $null
            try {
                $held = [PcCleaner5.Native]::HoldDirectory($node.Path)
                $folder = [IO.DirectoryInfo]::new($node.Path)
                foreach ($item in $folder.EnumerateFileSystemInfos()) {
                    if ($entries -ge $MaxEntries -or $clock.Elapsed.TotalSeconds -ge $MaxSeconds) {
                        $limited = $true
                        break
                    }
                    $entries++
                    if ($OnProgress -and ($entries % 2000 -eq 0)) { $null = & $OnProgress $row.Label $entries }
                    try {
                        $attr = $item.Attributes
                        if ($attr -band [IO.FileAttributes]::ReparsePoint) { $row.Skipped++; continue }
                        if ($attr -band [IO.FileAttributes]::Directory) {
                            if ($rule.TopLevelOnly) { continue }
                            if ($node.Depth -lt 80) {
                                $pending.Push(@{ Path = $item.FullName; Depth = $node.Depth + 1 })
                            } else { $row.Skipped++ }
                            continue
                        }
                        if (!(Test-PcPattern $item.Name $rule.Patterns)) { continue }
                        if ($attr -band $script:PcFileMask) { $row.Skipped++; continue }
                        if ($item.LastWriteTimeUtc -ge $threshold -or $item.CreationTimeUtc -ge $threshold) {
                            $row.Recent++
                            continue
                        }
                        if ($seen.Contains($item.FullName)) { continue }
                        $stamp = [PcCleaner5.Native]::Inspect($item.FullName, $held)
                        if ($stamp.WrittenUtc -ge $threshold -or $stamp.CreatedUtc -ge $threshold) {
                            $row.Recent++
                            continue
                        }
                        if ($files.Count -ge $MaxFiles) { $limited = $true; break }
                        $id = '{0:x8}.bin' -f $files.Count
                        $files.Add([pscustomobject]@{
                            Name = $id; Path = $item.FullName; Rule = $rule.Id; Token = $stamp.Token
                            Parent = $stamp.Parent; Bytes = $stamp.Bytes; ModifiedUtc = $stamp.WrittenUtc.ToString('o')
                        })
                        $null = $seen.Add($item.FullName)
                        $row.Files++
                        $row.Bytes += $stamp.Bytes
                        $bytes += $stamp.Bytes
                    } catch { $row.Skipped++ }
                }
            } catch {
                if ($node.Depth -eq 0) { $row.State = Get-PcErrorText $_ }
                $row.Skipped++
            } finally { if ($held) { $held.Dispose() } }
        }
        if ($limited) { break }
    }
    return [pscustomobject]@{
        Version = 1; CreatedUtc = $now.ToString('o'); Files = $files.ToArray(); Sources = $rows.ToArray()
        Bytes = $bytes; Checked = $entries; IsLimited = $limited; IsManual = $false
        VolumeId = $(if ($Volume) { $Volume.VolumeId } else { '' })
    }
}

function New-PcChildDirectory([string]$Parent, [string]$Name) {
    $held = [PcCleaner5.Native]::HoldDirectory($Parent)
    try {
        $path = Join-Path $Parent $Name
        try {
            $null = [IO.File]::GetAttributes($path)
        } catch {
            $failure = $_.Exception.GetBaseException()
            if ($failure -isnot [IO.DirectoryNotFoundException] -and $failure -isnot [IO.FileNotFoundException]) {
                throw
            }
            $null = [IO.Directory]::CreateDirectory($path)
        }
        $child = [PcCleaner5.Native]::HoldDirectory($path)
        $child.Dispose()
        return $path
    } finally { $held.Dispose() }
}

function Test-PcStandardUser {
    $principal = [Security.Principal.WindowsPrincipal]::new([Security.Principal.WindowsIdentity]::GetCurrent())
    return !$principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Open-PcState {
    if (!(Test-PcStandardUser)) { throw 'Запусти основную программу обычным двойным щелчком.' }
    if (![PcCleaner5.Native]::FixedNtfs($script:PcStatePath)) { throw 'Карантину нужен локальный том NTFS.' }
    if ($script:PcActiveVolumeId -and (Get-PcLiveVolumeId $script:PcStatePath) -ne $script:PcActiveVolumeId) {
        throw 'Диск изменился. Операция отменена.'
    }
    $state = New-PcChildDirectory ([IO.Path]::GetDirectoryName($script:PcStatePath)) ([IO.Path]::GetFileName($script:PcStatePath))
    $held = [PcCleaner5.Native]::HoldDirectory($state)
    try {
        $mutexId = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
        $mutex = [Threading.Mutex]::new($false, ('Global\PC_Cleaner_Universal_v6_' + $mutexId))
        try {
            try { $taken = $mutex.WaitOne(0) } catch [Threading.AbandonedMutexException] { $taken = $true }
            if (!$taken) { throw 'Уже выполняется другая операция PC Cleaner.' }
            return [pscustomobject]@{ Path = $state; Held = $held; Mutex = $mutex }
        } catch { $mutex.Dispose(); throw }
    } catch { $held.Dispose(); throw }
}

function Close-PcState($State) {
    try { $State.Mutex.ReleaseMutex() } finally {
        $State.Mutex.Dispose()
        $State.Held.Dispose()
    }
}

function Write-PcNewJson([string]$Path, $Value) {
    $data = [Text.UTF8Encoding]::new($false).GetBytes((ConvertTo-Json -InputObject $Value -Depth 6))
    Write-PcNewBytes $Path $data
}

function Get-PcQuarantineBatches {
    try { $null = [IO.File]::GetAttributes($script:PcStatePath) }
    catch {
        $failure = $_.Exception.GetBaseException()
        if ($failure -is [IO.DirectoryNotFoundException] -or $failure -is [IO.FileNotFoundException]) { return }
        throw
    }
    $held = [PcCleaner5.Native]::HoldDirectory($script:PcStatePath)
    try {
        $state = [IO.DirectoryInfo]::new($script:PcStatePath)
        foreach ($folder in $state.EnumerateDirectories('Q-*')) {
            if ($folder.Name -cnotmatch '^Q-[0-9]{8}T[0-9]{6}Z-[a-f0-9]{12}$') { continue }
            $batchHold = $null
            try {
                $batchHold = [PcCleaner5.Native]::HoldDirectory($folder.FullName)
                $count = 0
                $unknown = 0
                [long]$bytes = 0
                foreach ($file in $folder.EnumerateFileSystemInfos()) {
                    if ($file.Name -cin @('Manifest.json','Manifest.seal','Closed.json')) { continue }
                    if ($file.Name -cmatch '^[a-f0-9]{8}\.bin$' -and
                        !($file.Attributes -band ([IO.FileAttributes]'Directory, ReparsePoint'))) {
                        $count++
                        $bytes += $file.Length
                    } else { $unknown++ }
                }
                [pscustomobject]@{ Id = $folder.Name; Path = $folder.FullName; Files = $count; Bytes = $bytes
                    Unknown = $unknown; Date = $folder.CreationTime; Error = '' }
            } catch {
                [pscustomobject]@{ Id = $folder.Name; Path = $folder.FullName; Files = 0; Bytes = [long]0
                    Unknown = 0; Date = $null; Error = (Get-PcErrorText $_) }
            } finally { if ($batchHold) { $batchHold.Dispose() } }
        }
    } finally { $held.Dispose() }
}

function Add-PcIssue($Result, [string]$Path, [string]$Message) {
    $Result.Skipped++
    if ($Result.Issues.Count -lt 30) {
        $Result.Issues.Add([pscustomobject]@{ Path = $Path; Problem = $Message })
    }
}

function New-PcActionResult {
    return [pscustomobject]@{ Batch = ''; Done = 0; Skipped = 0; Missing = 0; Bytes = [long]0
        DiskDelta = $null; FreeBefore = $null; FreeAfter = $null
        JournalWarning = ''; Issues = [Collections.Generic.List[object]]::new()
        MovedNames = [Collections.Generic.List[string]]::new() }
}

function Get-PcDiskFree {
    try { return [IO.DriveInfo]::new([IO.Path]::GetPathRoot($script:PcStatePath)).AvailableFreeSpace }
    catch { return $null }
}

function Update-PcDiskMeasurement($Result,$Before) {
    $Result.FreeBefore = $Before
    $Result.FreeAfter = Get-PcDiskFree
    if ($null -ne $Result.FreeBefore -and $null -ne $Result.FreeAfter) {
        $Result.DiskDelta = $Result.FreeAfter - $Result.FreeBefore
    }
}

function Invoke-PcQuarantine {
    param($Plan, [object[]]$Rules, [switch]$Automatic)
    $result = New-PcActionResult
    if ($Plan.Files.Count -eq 0) { return $result }
    if ($Plan.Files.Count -gt 12000 -or $Plan.Version -ne 1 -or
        [DateTimeOffset]::Parse($Plan.CreatedUtc).UtcDateTime -lt [DateTime]::UtcNow.AddMinutes(-30)) {
        throw 'План устарел или повреждён. Запусти анализ ещё раз.'
    }
    if (!$Plan.VolumeId -or $Plan.VolumeId -ne $script:PcActiveVolumeId) { throw 'Том плана изменился. Повтори анализ.' }
    if ($Automatic -and $Plan.IsManual) { throw 'Выбранные вручную файлы перемещаются только через меню.' }
    $ruleMap = Get-PcRuleMap $Rules
    $state = Open-PcState
    try {
        $before = Get-PcDiskFree
        $existing = @(Get-PcQuarantineBatches)
        [long]$usedBytes = 0
        [long]$usedFiles = 0
        $active = 0
        foreach ($old in $existing) {
            if ($old.Error) { throw 'Часть карантина недоступна. Сначала проверь существующие партии в пункте 4.' }
            $usedBytes += $old.Bytes
            $usedFiles += $old.Files
            if ($old.Files -gt 0) { $active++ }
        }
        $byteLimit = if ($Automatic) { 2GB } elseif ($Plan.IsManual) { 200GB } else { 30GB }
        $remaining = $byteLimit - $usedBytes
        $remainingFiles = 60000 - $usedFiles
        if ($remaining -lt 0 -or $remainingFiles -lt 1 -or $active -ge 64) {
            throw 'Достигнут лимит карантина. Открой пункт карантина и выбери предыдущую партию.'
        }
        $selected = [Collections.Generic.List[object]]::new()
        $batchVolumeRoot = [IO.Path]::GetPathRoot($state.Path)
        foreach ($item in $Plan.Files) {
            $allowed = if ($Plan.IsManual) {
                $item.Rule -ceq '__manual__' -and (Test-PcManualPath $item.Path)
            } else { $ruleMap.ContainsKey($item.Rule) -and (Test-PcRuleFile $ruleMap[$item.Rule] $item.Path) }
            if (!$allowed -or [IO.Path]::GetPathRoot($item.Path) -ne $batchVolumeRoot -or
                $item.Name -cnotmatch '^[a-f0-9]{8}\.bin$' -or $item.Bytes -lt 0) {
                Add-PcIssue $result $item.Path 'Файл вышел за границы правила.'
                continue
            }
            if ($item.Bytes -gt $remaining -or $remainingFiles -eq 0) {
                Add-PcIssue $result $item.Path 'Лимит карантина.'
                continue
            }
            $selected.Add($item)
            $remaining -= $item.Bytes
            $remainingFiles--
        }
        if ($selected.Count -eq 0) { return $result }
        $batchName = 'Q-{0}-{1}' -f [DateTime]::UtcNow.ToString('yyyyMMddTHHmmssZ'), [guid]::NewGuid().ToString('N').Substring(0,12)
        $batch = New-PcChildDirectory $state.Path $batchName
        $held = [PcCleaner5.Native]::HoldDirectory($batch)
        try {
            $manifest = [ordered]@{ Version = 1; Id = $batchName; CreatedUtc = [DateTime]::UtcNow.ToString('o')
                Automatic = [bool]$Automatic; IsManual = [bool]$Plan.IsManual
                VolumeId = $Plan.VolumeId; VolumeRoot = $batchVolumeRoot; Files = $selected.ToArray() }
            # Durable intent precedes every move. Recovery uses only the numbered files actually present.
            Write-PcSealedManifest $batch $manifest
            $result.Batch = $batchName
            $processes = @{}
            foreach ($item in $selected) {
                $rule = $ruleMap[$item.Rule]
                if ($rule -and $rule.Processes.Count -gt 0) {
                    $key = $rule.Processes -join ','
                    $now = [DateTime]::UtcNow
                    if (!$processes.ContainsKey($key) -or $processes[$key].Checked -lt $now.AddSeconds(-1)) {
                        $processes[$key] = @{ Checked = $now; Active = (Test-PcProcessActive $rule) }
                    }
                    if ($processes[$key].Active) {
                        Add-PcIssue $result $item.Path 'Приложение запустилось.'
                        continue
                    }
                }
                $locked = $null
                try {
                    $locked = [PcCleaner5.Native]::LockFile($item.Path, $item.Token, $item.Parent)
                    $locked.Move($batch, $item.Name, $null)
                    $result.Done++
                    $result.MovedNames.Add($item.Name)
                    $result.Bytes += $item.Bytes
                } catch { Add-PcIssue $result $item.Path (Get-PcErrorText $_) }
                finally { if ($locked) { $locked.Dispose() } }
            }
        } finally { $held.Dispose() }
        Update-PcDiskMeasurement $result $before
        return $result
    } finally { Close-PcState $state }
}

function Read-PcManifest([string]$Batch, $Held, [string]$Name = 'Manifest.json') {
    $path = Join-Path $Batch $Name
    $file = [PcCleaner5.Native]::Inspect($path, $Held)
    if ($file.Bytes -lt 2 -or $file.Bytes -gt 48MB) { throw 'Некорректный размер журнала карантина.' }
    $raw = [IO.File]::ReadAllBytes($path)
    $seal = $null
    if ($Name -ceq 'Manifest.json') { $seal = Read-PcManifestSeal $Batch $Held $raw }
    $journal = [Text.Encoding]::UTF8.GetString($raw) | ConvertFrom-Json -ErrorAction Stop
    if ($journal.Version -ne 1 -or $journal.Id -cne [IO.Path]::GetFileName($Batch) -or
        @($journal.Files).Count -gt 12000 -or ($Name -ceq 'Closed.json' -and $journal.Files.Count)) {
        throw 'Некорректный журнал карантина.'
    }
    if ($Name -ceq 'Manifest.json' -and ($journal.VolumeId -ne $script:PcActiveVolumeId -or
        $journal.VolumeRoot -cnotmatch '^[A-Z]:\\$')) { throw 'Журнал относится к другому диску.' }
    $seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach ($item in $journal.Files) {
        if ($item.Name -cnotmatch '^[a-f0-9]{8}\.bin$' -or !$seen.Add($item.Name) -or
            $item.Token -cnotmatch '^[a-f0-9]{80}$' -or $item.Parent -cnotmatch '^[a-f0-9]{40}$' -or
            $item.Bytes -lt 0) { throw 'Некорректная запись журнала карантина.' }
    }
    if ([PcCleaner5.Native]::Inspect($path, $Held).Token -cne $file.Token) {
        throw 'Журнал карантина изменился во время чтения.'
    }
    $journal | Add-Member -MemberType NoteProperty -Name RuntimeStamp -Value $file -Force
    $journal | Add-Member -MemberType NoteProperty -Name RuntimeSeal -Value $seal -Force
    return $journal
}

function Close-PcBatchJournal([string]$Batch, $Held, $Manifest, $Result, [string]$Action) {
    if ($Result.Skipped -or !$Manifest.Files.Count) { return }
    if ([IO.Directory]::EnumerateFileSystemEntries($Batch) | Where-Object {
        [IO.Path]::GetFileName($_) -cnotin @('Manifest.json','Manifest.seal','Closed.json')
    } | Select-Object -First 1) { return }
    $receiptPath = Join-Path $Batch 'Closed.json'
    if (![IO.File]::Exists($receiptPath)) {
        $receipt = [ordered]@{
            Version = 1; Id = $Manifest.Id; CreatedUtc = $Manifest.CreatedUtc
            ClosedUtc = [DateTime]::UtcNow.ToString('o'); Action = $Action
            Automatic = $Manifest.Automatic; LastFiles = $Result.Done; LastBytes = $Result.Bytes; Files = @()
        }
        Write-PcNewJson $receiptPath $receipt
    }
    $verified = Read-PcManifest $Batch $Held 'Closed.json'
    if ($verified.Files.Count) { return }
    $path = Join-Path $Batch 'Manifest.json'
    $stamp = $Manifest.RuntimeStamp
    $locked = [PcCleaner5.Native]::LockFile($path, $stamp.Token, $stamp.Parent)
    try { $locked.Erase() } finally { $locked.Dispose() }
    $seal = $Manifest.RuntimeSeal
    if ($seal) {
        $locked = [PcCleaner5.Native]::LockFile((Join-Path $Batch 'Manifest.seal'), $seal.Token, $seal.Parent)
        try { $locked.Erase() } finally { $locked.Dispose() }
    }
}

function Invoke-PcQuarantineAction {
    param(
        [Parameter(Mandatory)][string]$Id,
        [Parameter(Mandatory)][ValidateSet('Restore','Purge')][string]$Action
    )
    if ($Id -cnotmatch '^Q-[0-9]{8}T[0-9]{6}Z-[a-f0-9]{12}$') { throw 'Некорректный номер партии.' }
    $result = New-PcActionResult
    $result.Batch = $Id
    $state = Open-PcState
    try {
        $batch = Join-Path $state.Path $Id
        $held = [PcCleaner5.Native]::HoldDirectory($batch)
        try {
            $journalName = if ([IO.File]::Exists((Join-Path $batch 'Manifest.json'))) { 'Manifest.json' } else { 'Closed.json' }
            $manifest = Read-PcManifest $batch $held $journalName
            $before = Get-PcDiskFree
            foreach ($item in $manifest.Files) {
                $path = Join-Path $batch $item.Name
                try {
                    $null = [IO.File]::GetAttributes($path)
                } catch {
                    $failure = $_.Exception.GetBaseException()
                    if ($failure -is [IO.FileNotFoundException]) { $result.Missing++ }
                    else { Add-PcIssue $result $item.Path $failure.Message }
                    continue
                }
                $locked = $null
                try {
                    $locked = [PcCleaner5.Native]::LockFile($path, $item.Token, $null)
                    if ($Action -eq 'Restore') {
                        $original = Convert-PcJournalPath $item.Path $manifest.VolumeRoot ([IO.Path]::GetPathRoot($state.Path))
                        # The signed journal binds the approved original path and directory identity.
                        $locked.Move([IO.Path]::GetDirectoryName($original), [IO.Path]::GetFileName($original), $item.Parent)
                    } else { $locked.Erase() }
                    $locked.Dispose()
                    $locked = $null
                    $result.Done++
                    $result.Bytes += [long]$item.Bytes
                } catch { Add-PcIssue $result $item.Path (Get-PcErrorText $_) }
                finally { if ($locked) { $locked.Dispose() } }
            }
            try { Close-PcBatchJournal $batch $held $manifest $result $Action }
            catch { $result.JournalWarning = Get-PcErrorText $_ }
            Update-PcDiskMeasurement $result $before
        } finally { $held.Dispose() }
        return $result
    } finally { Close-PcState $state }
}
