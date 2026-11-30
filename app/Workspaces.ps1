if (-not ('System.Security.Cryptography.ProtectedData' -as [type]) -and $PSVersionTable.PSEdition -eq 'Desktop') {
    Add-Type -AssemblyName System.Security
}

function Get-PcLiveVolumeId([string]$Path) {
    return [PcCleaner6Volumes.VolumeApi]::GetVolumeId([IO.Path]::GetPathRoot($Path))
}

function Get-PcDigest([byte[]]$Data) {
    $sha = [Security.Cryptography.SHA256]::Create()
    try { return ,$sha.ComputeHash($Data) } finally { $sha.Dispose() }
}

function Get-PcTextDigest([string]$Text) {
    return ([BitConverter]::ToString((Get-PcDigest ([Text.Encoding]::UTF8.GetBytes($Text)))).Replace('-','').ToLowerInvariant())
}

function Write-PcNewBytes([string]$Path, [byte[]]$Data) {
    $stream = [IO.FileStream]::new($Path, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write,
        [IO.FileShare]::Read, 4096, [IO.FileOptions]::WriteThrough)
    try {
        $stream.Write($Data, 0, $Data.Length)
        $stream.Flush($true)
    } finally { $stream.Dispose() }
}

function Write-PcSealedManifest([string]$Batch, $Manifest) {
    $raw = [Text.UTF8Encoding]::new($false).GetBytes((ConvertTo-Json -InputObject $Manifest -Depth 6))
    $seal = [Security.Cryptography.ProtectedData]::Protect((Get-PcDigest $raw), $null,
        [Security.Cryptography.DataProtectionScope]::CurrentUser)
    Write-PcNewBytes (Join-Path $Batch 'Manifest.json') $raw
    Write-PcNewBytes (Join-Path $Batch 'Manifest.seal') $seal
}

function Read-PcManifestSeal([string]$Batch, $Held, [byte[]]$Raw) {
    $path = Join-Path $Batch 'Manifest.seal'
    $stamp = [PcCleaner5.Native]::Inspect($path, $Held)
    if ($stamp.Bytes -lt 16 -or $stamp.Bytes -gt 8192) { throw 'Печать журнала карантина повреждена.' }
    try {
        $sealed = [IO.File]::ReadAllBytes($path)
        $proof = [Security.Cryptography.ProtectedData]::Unprotect($sealed, $null,
            [Security.Cryptography.DataProtectionScope]::CurrentUser)
        if ([Convert]::ToBase64String($proof) -cne [Convert]::ToBase64String((Get-PcDigest $Raw)) -or
            [PcCleaner5.Native]::Inspect($path, $Held).Token -cne $stamp.Token) {
            throw 'Содержимое журнала изменилось.'
        }
    } catch { throw 'Журнал изменён, повреждён или создан другим пользователем Windows.' }
    return $stamp
}

function Convert-PcJournalPath([string]$Path, [string]$OldRoot, [string]$CurrentRoot) {
    if (!$Path.StartsWith($OldRoot, [StringComparison]::Ordinal) -or $Path.Length -le $OldRoot.Length) {
        throw 'Путь не относится к исходному диску.'
    }
    return [PcCleaner5.Native]::LocalPath($CurrentRoot + $Path.Substring($OldRoot.Length))
}

function Get-PcWorkspaceFolderName {
    $sid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    return 'PC_Cleaner_Quarantine_v6_' + (Get-PcTextDigest $sid).Substring(0,12)
}

function Test-PcWorkspaceName([string]$Path) {
    $prefix = [regex]::Escape((Get-PcWorkspaceFolderName))
    return [IO.Path]::GetFileName($Path) -cmatch ('^{0}_[a-f0-9]{{12}}$' -f $prefix)
}

function Write-PcWorkspaceMarker($Volume, [string]$Path, $Held) {
    $data = [Text.Encoding]::UTF8.GetBytes((ConvertTo-Json -Compress -InputObject ([ordered]@{
        Version = 1; VolumeId = $Volume.VolumeId; RelativeDir = $Path.Substring($Volume.Root.Length)
        Identity = $Held.Identity
    })))
    $proof = [Security.Cryptography.ProtectedData]::Protect($data, $null, [Security.Cryptography.DataProtectionScope]::CurrentUser)
    Write-PcNewBytes (Join-Path $Path 'Workspace.id') $proof
}

function Test-PcWorkspaceMarker($Volume, [string]$Path, $Held) {
    try {
        $markerPath = Join-Path $Path 'Workspace.id'
        $stamp = [PcCleaner5.Native]::Inspect($markerPath, $Held)
        if ($stamp.Bytes -lt 16 -or $stamp.Bytes -gt 8192) { return $false }
        $raw = [Security.Cryptography.ProtectedData]::Unprotect([IO.File]::ReadAllBytes($markerPath), $null,
            [Security.Cryptography.DataProtectionScope]::CurrentUser)
        $entry = [Text.Encoding]::UTF8.GetString($raw) | ConvertFrom-Json
        return $entry.Version -eq 1 -and $entry.VolumeId -eq $Volume.VolumeId -and
            $entry.RelativeDir -ceq $Path.Substring($Volume.Root.Length) -and $entry.Identity -ceq $Held.Identity -and
            $stamp.Token -ceq [PcCleaner5.Native]::Inspect($markerPath, $Held).Token
    } catch { return $false }
}

function Get-PcWorkspaceLocationKey($Identity, $VolumeId, $RelativeDir) {
    return (Get-PcTextDigest ("{0}|{1}|{2}" -f $Identity, $VolumeId.ToUpperInvariant(), $RelativeDir)).Substring(0,32)
}

function Get-PcWorkspaceLocations {
    param([object[]]$Volumes = @(Get-PcLocalVolumes))
    $homePath = $script:PcHomeStatePath
    $homeVolume = $Volumes | Where-Object { $_.Root -eq [IO.Path]::GetPathRoot($homePath) -and $_.CanClean } |
        Select-Object -First 1
    if ($homeVolume -and (Test-PcSafeDirectory $homePath)) {
        $homeHeld = [PcCleaner5.Native]::HoldDirectory($homePath)
        try {
            [pscustomobject]@{ Path = $homePath; VolumeId = $homeVolume.VolumeId; Identity = $homeHeld.Identity
                Root = $homeVolume.Root; LastPath = $homePath; Status = 'Доступен' }
        } finally { $homeHeld.Dispose() }
    }
    $dir = Join-Path $homePath 'Locations'
    if (!(Test-PcSafeDirectory $dir)) { return }
    $held = [PcCleaner5.Native]::HoldDirectory($dir)
    try {
        foreach ($file in ([IO.DirectoryInfo]::new($dir)).EnumerateFiles('S-*.json')) {
            if ($file.Name -cnotmatch '^S-[a-f0-9]{32}\.json$') { continue }
            try {
                $stamp = [PcCleaner5.Native]::Inspect($file.FullName, $held)
                if ($stamp.Bytes -gt 128KB) { continue }
                $entry = [IO.File]::ReadAllText($file.FullName, [Text.Encoding]::UTF8) | ConvertFrom-Json
                $identity = [string]$entry.Identity
                $relative = [string]$entry.RelativeDir
                $id = [string]$entry.VolumeId
                if ($entry.Version -ne 1 -or $identity -cnotmatch '^[a-f0-9]{40}$' -or
                    $id -notmatch '^\\\\\?\\Volume\{[0-9a-f-]{36}\}\\$' -or
                    $entry.LastRoot -cnotmatch '^[A-Z]:\\$' -or
                    $file.BaseName -cne ('S-' + (Get-PcWorkspaceLocationKey $identity $id $relative))) { continue }
                $last = [PcCleaner5.Native]::LocalPath($entry.LastRoot + $relative)
                if (!(Test-PcWorkspaceName $last)) { continue }
                $volume = $Volumes | Where-Object { $_.VolumeId -eq $id -and $_.CanClean } |
                    Sort-Object Root | Select-Object -First 1
                $path = $null
                $status = 'Диск отключён или недоступен'
                if ($volume) {
                    $status = 'Папка карантина недоступна или заменена'
                    $candidate = [PcCleaner5.Native]::LocalPath($volume.Root + $relative)
                    if (Test-PcSafeDirectory $candidate) {
                        $record = [PcCleaner5.Native]::HoldDirectory($candidate)
                        try {
                            if ($record.Identity -ceq $identity -and (Test-PcWorkspaceMarker $volume $candidate $record)) {
                                $path = $candidate
                                $status = 'Доступен'
                            }
                        } finally { $record.Dispose() }
                    }
                }
                [pscustomobject]@{ Path = $path; VolumeId = $id; Identity = $identity
                    Root = $(if ($volume) { $volume.Root } else { $null }); LastPath = $last; Status = $status }
            } catch { continue }
        }
    } finally { $held.Dispose() }
}

function Register-PcWorkspaceLocation($Volume, [string]$Path, [string]$Identity) {
    $homeState = Open-PcState
    try {
        $dir = New-PcChildDirectory $homeState.Path 'Locations'
        $held = [PcCleaner5.Native]::HoldDirectory($dir)
        try {
            $relative = $Path.Substring($Volume.Root.Length)
            $key = Get-PcWorkspaceLocationKey $Identity $Volume.VolumeId $relative
            $name = Join-Path $dir ('S-' + $key + '.json')
            if (![IO.File]::Exists($name)) {
                Write-PcNewJson $name ([ordered]@{ Version = 1; VolumeId = $Volume.VolumeId
                    LastRoot = $Volume.Root; RelativeDir = $relative; Identity = $Identity })
            }
            $verified = Get-PcWorkspaceLocations -Volumes @($Volume) |
                Where-Object { $_.Path -ceq $Path -and $_.Identity -ceq $Identity } |
                Select-Object -First 1
            if (!$verified) { throw 'Не удалось подтвердить регистрацию карантина.' }
            return $verified
        } finally { $held.Dispose() }
    } finally { Close-PcState $homeState }
}

function Initialize-PcWorkspace {
    param($Volume, [string[]]$Parents)
    if (!$Volume.CanClean -or (Get-PcLiveVolumeId $Volume.Root) -ne $Volume.VolumeId) {
        throw 'Выбранный том недоступен для очистки.'
    }
    if (!(Test-PcStandardUser)) { throw 'Запусти программу обычным двойным щелчком.' }
    $homePath = $script:PcHomeStatePath
    if ([IO.Path]::GetPathRoot($homePath) -eq $Volume.Root) {
        $path = New-PcChildDirectory ([IO.Path]::GetDirectoryName($homePath)) ([IO.Path]::GetFileName($homePath))
        $held = [PcCleaner5.Native]::HoldDirectory($path)
        try {
            return [pscustomobject]@{ Path = $path; VolumeId = $Volume.VolumeId; Identity = $held.Identity
                Root = $Volume.Root; LastPath = $path; Status = 'Доступен' }
        } finally { $held.Dispose() }
    }
    $existing = @(Get-PcWorkspaceLocations -Volumes @($Volume) | Where-Object { $_.Path -and $_.VolumeId -eq $Volume.VolumeId })
    if ($existing.Count) { return $existing[0] }
    $failure = ''
    foreach ($parent in (@($Parents) + @($Volume.Root) | Select-Object -Unique)) {
        if (!$parent -or [IO.Path]::GetPathRoot($parent) -ne $Volume.Root) { continue }
        try {
            $folderName = (Get-PcWorkspaceFolderName) + '_' + [guid]::NewGuid().ToString('N').Substring(0,12)
            $path = New-PcPrivateWorkspaceDirectory $parent $folderName
            $held = [PcCleaner5.Native]::HoldDirectory($path)
            try {
                Write-PcWorkspaceMarker $Volume $path $held
                return Register-PcWorkspaceLocation $Volume $path $held.Identity
            } finally { $held.Dispose() }
        } catch { $failure = Get-PcErrorText $_ }
    }
    throw ('Не удалось создать карантин на {0}. {1}' -f $Volume.Root, $failure)
}

function New-PcPrivateWorkspaceDirectory([string]$Parent, [string]$Name) {
    return [PcCleaner5.Native]::CreatePrivateDirectory($Parent,$Name)
}

function Import-PcWorkspaceLocation([string]$Path) {
    $path = [PcCleaner5.Native]::LocalPath($Path)
    $volume = Resolve-PcVolumeForPath -Path $path
    if (!$volume -or !$volume.CanClean -or !(Test-PcWorkspaceName $path)) {
        throw 'Выбери папку PC_Cleaner_Quarantine_v6 на локальном томе NTFS.'
    }
    $held = [PcCleaner5.Native]::HoldDirectory($path)
    try {
        if (!(Test-PcWorkspaceMarker $volume $path $held)) {
            throw 'Эта папка была перемещена внутри диска, изменена или создана другим пользователем Windows.'
        }
        return Register-PcWorkspaceLocation $volume $path $held.Identity
    } finally { $held.Dispose() }
}

function Use-PcWorkspace($Location, [scriptblock]$Action) {
    if (!$Location.Path -or (Get-PcLiveVolumeId $Location.Path) -ne $Location.VolumeId) {
        throw 'Диск карантина недоступен.'
    }
    $held = [PcCleaner5.Native]::HoldDirectory($Location.Path)
    $previous = $script:PcStatePath
    $previousId = $script:PcActiveVolumeId
    try {
        if ($held.Identity -cne $Location.Identity) { throw 'Папка карантина заменена.' }
        $script:PcStatePath = $Location.Path
        $script:PcActiveVolumeId = $Location.VolumeId
        & $Action
    } finally {
        $script:PcStatePath = $previous
        $script:PcActiveVolumeId = $previousId
        $held.Dispose()
    }
}

function Test-PcManualPath([string]$Path) {
    try {
        $full = [PcCleaner5.Native]::LocalPath($Path)
        $root = [IO.Path]::GetPathRoot($full)
        if ($full -ceq $root) { return $false }
        $parts = $full.Substring($root.Length).Split('\')
        if ($parts[0] -in @('Windows','Windows.old','Program Files','Program Files (x86)','ProgramData',
            'WindowsApps','WpSystem','Boot','EFI','Recovery','System Volume Information','$Recycle.Bin',
            '$WINDOWS.~BT','$WINDOWS.~WS','$WinREAgent','Config.Msi','Documents and Settings','MSOCache')) { return $false }
        foreach ($part in $parts) {
            if ($part -match '^PC_Cleaner_(Universal_v[456]|Quarantine_v6_)' -or
                $part -in @('AppData','.git','.svn')) { return $false }
        }
        $name = $parts[$parts.Count - 1]
        if ($name -match '^(bootmgr|bootnxt|ntldr|ntdetect\.com|ntuser\.dat(\..*)?|usrclass\.dat(\..*)?|desktop\.ini)$' -or
            [IO.Path]::GetExtension($name) -eq '.sys') { return $false }
        $profile = [Environment]::GetFolderPath('UserProfile')
        if ($parts[0] -eq 'Users' -and !$full.StartsWith($profile.TrimEnd('\') + '\', [StringComparison]::OrdinalIgnoreCase)) {
            return $false
        }
        foreach ($protected in @([Environment]::GetFolderPath('Windows'), [Environment]::GetFolderPath('ProgramFiles'),
            [Environment]::GetFolderPath('CommonApplicationData'))) {
            if ($protected -and ($full -eq $protected -or
                $full.StartsWith($protected.TrimEnd('\') + '\', [StringComparison]::OrdinalIgnoreCase))) { return $false }
        }
        if ([IO.Path]::GetDirectoryName($full) -eq $script:PcProgramRoot -and $name -in @('PC_Cleaner.ps1',
            'START_PC_CLEANER.cmd','PcCleaner.Native.dll','Engine.ps1','Native.cs','VolumeNative.cs','Catalog.ps1',
            'ExtraCatalog.ps1','Compat.ps1','Workspaces.ps1','Explorer.ps1','Inventory.ps1','Duplicates.ps1',
            'Diagnostics.ps1','Automation.ps1','ПРОЧТИ_СНАЧАЛА.txt','SHA256SUMS.txt','PcCleaner.exe','PcCleaner.ico',
            'PcCleaner.Gui.ps1','GuiBackend.ps1','ReviewGui.ps1','GuiLauncher.cs',
            'MainWindow.xaml','ReviewWindow.xaml','QuarantineWindow.xaml','SearchWindow.xaml','SearchGui.ps1',
            'SearchScan.ps1','FullSearchGuiBackend.ps1','FullDuplicates.ps1','DuplicateIndex.cs',
            'Dashboard.xaml','DashboardGui.ps1','DashboardBackend.ps1','RecommendedGui.ps1','RecommendedBackend.ps1','Maintenance.ps1',
            'CopyVerifyWindow.xaml','CopyVerifyGui.ps1','CopyVerifyBackend.ps1','CopyVerifyNative.cs',
            'EmptyPlanWindow.xaml','DeepCleanupBackend.ps1')) { return $false }
        return $true
    } catch { return $false }
}

function New-PcManualPlan {
    param($Volume, [string[]]$Paths, [System.Collections.IDictionary]$Expected)
    if (!$Volume.CanClean -or (Get-PcLiveVolumeId $Volume.Root) -ne $Volume.VolumeId) {
        throw 'Выбранный том недоступен для очистки.'
    }
    $files = [Collections.Generic.List[object]]::new()
    $skips = [Collections.Generic.List[object]]::new()
    [long]$bytes = 0
    $seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach ($path in $Paths) {
        $held = $null
        try {
            $full = [PcCleaner5.Native]::LocalPath($path)
            if ([IO.Path]::GetPathRoot($full) -ne $Volume.Root -or !(Test-PcManualPath $full)) {
                throw 'Путь защищён или расположен на другом диске.'
            }
            if (!$seen.Add($full)) { continue }
            if ($files.Count -ge 200) { throw 'Максимум 200 файлов за ручной выбор.' }
            $held = [PcCleaner5.Native]::HoldDirectory([IO.Path]::GetDirectoryName($full))
            $stamp = [PcCleaner5.Native]::Inspect($full, $held)
            if ($Expected -and $Expected.ContainsKey($full)) {
                $proof = $Expected[$full]
                if ($stamp.Token -cne $proof.Token -or $stamp.Parent -cne $proof.Parent) {
                    throw 'Файл или его папка изменились после поиска. Выполни поиск заново.'
                }
            }
            $files.Add([pscustomobject]@{ Name = ('{0:x8}.bin' -f $files.Count); Path = $full; Rule = '__manual__'
                Token = $stamp.Token; Parent = $stamp.Parent; Bytes = $stamp.Bytes; ModifiedUtc = $stamp.WrittenUtc.ToString('o') })
            $bytes += $stamp.Bytes
        } catch {
            if ($skips.Count -lt 30) { $skips.Add([pscustomobject]@{ Path = $path; Problem = (Get-PcErrorText $_) }) }
        } finally { if ($held) { $held.Dispose() } }
    }
    [pscustomobject]@{ Version = 1; CreatedUtc = [DateTime]::UtcNow.ToString('o'); VolumeId = $Volume.VolumeId
        IsManual = $true; IsLimited = ($Paths.Count -gt 200); Checked = $Paths.Count
        Files = $files.ToArray(); Bytes = $bytes; Sources = @(); ManualSkipped = $skips.ToArray() }
}
