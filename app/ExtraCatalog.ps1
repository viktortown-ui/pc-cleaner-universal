# Steam регистрирует клиент в Windows, а дополнительные библиотеки перечисляет в libraryfolders.vdf.
# https://help.steampowered.com/en/faqs/view/4bd4-4528-6b2e-8327
# https://store.steampowered.com/oldnews/35534
function ConvertTo-PcSteamDirectory {
    param([string]$Path)

    if ([string]::IsNullOrWhiteSpace($Path) -or
        $Path -notmatch '^[A-Za-z]:[\\/]' -or
        $Path.Substring(2) -match '[:<>"|?*\x00-\x1f]') {
        return
    }
    try {
        $pathText = $Path.Substring(0, 1).ToUpperInvariant() + $Path.Substring(1).Replace('/', '\')
        $prefix = [IO.Path]::GetPathRoot($pathText)
        $directory = [IO.Path]::GetFullPath($pathText)
        if ($pathText.TrimEnd('\') -cne $directory.TrimEnd('\')) { return }
        if ($directory.Length -gt $prefix.Length) { $directory = $directory.TrimEnd('\') }
        if (Test-PcSafeDirectory -Path $directory) { return $directory }
    } catch {
        return
    }
}

function Test-PcSteamPlainFile {
    param([string]$Path)

    try {
        $attributes = [IO.File]::GetAttributes($Path)
        return !(($attributes -band [IO.FileAttributes]'Directory, ReparsePoint, Offline') -ne 0)
    } catch {
        return $false
    }
}

function Get-PcSteamClientRoots {
    $registryLocations = @(
        @{ Key = 'HKCU:\Software\Valve\Steam'; Name = 'SteamPath' }
        @{ Key = 'HKLM:\SOFTWARE\WOW6432Node\Valve\Steam'; Name = 'InstallPath' }
        @{ Key = 'HKLM:\SOFTWARE\Valve\Steam'; Name = 'InstallPath' }
    )
    $seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($location in $registryLocations) {
        try {
            $entry = Get-ItemProperty -LiteralPath $location.Key -Name $location.Name -ErrorAction Stop
            $path = ConvertTo-PcSteamDirectory ([string]$entry.PSObject.Properties[$location.Name].Value)
            if (!$path -or !$seen.Add($path)) { continue }
            $exe = [IO.Path]::Combine($path, 'steam.exe')
            if (!(Test-PcSteamPlainFile $exe)) { continue }
            $version = [Diagnostics.FileVersionInfo]::GetVersionInfo($exe)
            if ($version.ProductName -eq 'Steam' -and $version.CompanyName -match '^Valve( Corporation)?$') { $path }
        } catch {
            continue
        }
    }
}

function ConvertFrom-PcSteamLibraryVdf {
    param([string]$Text)

    # Стандартные quoted KeyValues. Читаются только записи с номером библиотеки и их прямое поле path.
    $token = [regex]::new('\G(?:[ \t\r\n\uFEFF]+|//[^\r\n]*|(?<brace>[{}])|"(?<value>(?:[^"\\]|\\.)*)")',
        [Text.RegularExpressions.RegexOptions]::CultureInvariant, [TimeSpan]::FromSeconds(1))
    $items = [Collections.Generic.List[string]]::new()
    $indices = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    $indexPattern = '^(0|[1-9][0-9]{0,8})$'
    $depth = 0
    $offset = 0
    $key = $null
    $inLibrary = $false
    $hasPath = $false
    $closed = $false
    while ($offset -lt $Text.Length) {
        $match = $token.Match($Text, $offset)
        if (!$match.Success) { return }
        $offset += $match.Length
        if ($match.Groups['value'].Success) {
            if ($closed) { return }
            $value = $match.Groups['value'].Value
            if ($null -eq $key) { $key = $value; continue }
            if ($depth -eq 0) { return }
            if ($depth -eq 1 -and $key -match $indexPattern) {
                if (!$indices.Add($key) -or $indices.Count -gt 256) { return }
                $items.Add($value)
            } elseif ($depth -eq 2 -and $inLibrary -and $key -ieq 'path') {
                if ($hasPath) { return }
                $hasPath = $true
                $items.Add($value)
            }
            $key = $null
            continue
        }
        switch ($match.Groups['brace'].Value) {
            '{' {
                if ($closed -or $null -eq $key -or $depth -ge 16) { return }
                if ($depth -eq 0 -and $key -ine 'libraryfolders') { return }
                if ($depth -eq 1) {
                    $inLibrary = $key -match $indexPattern
                    if ($inLibrary -and (!$indices.Add($key) -or $indices.Count -gt 256)) { return }
                    $hasPath = $false
                }
                if ($depth -eq 2 -and $inLibrary -and $key -ieq 'path') { return }
                $depth++
                $key = $null
            }
            '}' {
                if ($depth -le 0 -or $null -ne $key) { return }
                $depth--
                if ($depth -eq 1) { $inLibrary = $false }
                if ($depth -eq 0) { $closed = $true }
            }
        }
    }
    if (!$closed) { return }
    foreach ($raw in $items) {
        if ($raw -match '^(?:[^\\]|\\[\\"])*$') { $raw -replace '\\([\\"])', '$1' }
    }
}

function Get-PcSteamLibraryPaths {
    param([string]$ClientRoot)

    $steamApps = [IO.Path]::Combine($ClientRoot, 'steamapps')
    if (!(Test-PcSafeDirectory -Path $steamApps)) { return }
    $ClientRoot

    # В ранних версиях файл лежал в config. Для текущего клиента выбирается steamapps.
    foreach ($directory in @($steamApps, [IO.Path]::Combine($ClientRoot, 'config'))) {
        if (!(Test-PcSafeDirectory -Path $directory)) { continue }
        $index = [IO.Path]::Combine($directory, 'libraryfolders.vdf')
        if (!(Test-PcSteamPlainFile $index)) { continue }
        try {
            $reader = [IO.StreamReader]::new($index, [Text.UTF8Encoding]::new($false, $true), $true)
            try {
                if ($reader.BaseStream.Length -le 1MB) {
                    $text = $reader.ReadToEnd()
                    if ($text.Length -le 1MB) { ConvertFrom-PcSteamLibraryVdf $text }
                }
            } finally {
                $reader.Dispose()
            }
        } catch {
            # Устаревший или временно недоступный индекс можно проверить при следующем запуске.
        }
        break
    }
}

function Get-PcExtraCleanupRules {
    [CmdletBinding()]
    param(
        [ValidateSet('Safe','Deep')][string]$Profile = 'Safe',
        [string[]]$Volumes,
        [AllowEmptyCollection()][object[]]$VolumeInventory
    )

    if ($Profile -ne 'Deep') { return }
    $filter = $PSBoundParameters.ContainsKey('Volumes')
    $driveFilter = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($drive in $Volumes) {
        if ($drive -match '^[A-Za-z]:[\\/]?$') { $null = $driveFilter.Add($drive.Substring(0, 2) + '\') }
    }
    $identities = @{}
    $volumesLoaded = $PSBoundParameters.ContainsKey('VolumeInventory')
    $libraries = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($client in (Get-PcSteamClientRoots)) {
        foreach ($rawPath in (Get-PcSteamLibraryPaths -ClientRoot $client)) {
            $library = ConvertTo-PcSteamDirectory $rawPath
            if (!$library -or !$libraries.Add($library)) { continue }
            $drive = [IO.Path]::GetPathRoot($library)
            if ($filter -and !$driveFilter.Contains($drive)) { continue }

            $shaderRoot = [IO.Path]::Combine($library, 'steamapps\shadercache')
            if (!(Test-PcSafeDirectory -Path $shaderRoot)) { continue }
            if (!$volumesLoaded) {
                $VolumeInventory = @(Get-PcLocalVolumes)
                $volumesLoaded = $true
            }
            if (!$identities.ContainsKey($drive)) {
                $volume = Resolve-PcVolumeForPath -Path $drive -Volumes $VolumeInventory
                $identities[$drive] = if ($volume -and $volume.CanClean -and $volume.VolumeId) { $volume.VolumeId }
            }
            $volumeId = $identities[$drive]
            if (!$volumeId) { continue }

            try {
                $appDirectories = @([IO.Directory]::EnumerateDirectories($shaderRoot) | Select-Object -First 4096)
            } catch {
                continue
            }
            foreach ($appDirectory in ($appDirectories | Sort-Object)) {
                $appName = [IO.Path]::GetFileName($appDirectory)
                [uint32]$appid = 0
                if ($appName -notmatch '^[1-9][0-9]{0,9}$' -or
                    ![uint32]::TryParse($appName, [ref]$appid) -or
                    !(Test-PcSafeDirectory -Path $appDirectory)) { continue }

                # В shadercache бывают и другие данные. Включены только известные имена файлов шейдеров.
                $patterns = @('steam_pipeline_cache.foz', 'steamapp_pipeline_cache.foz',
                    'steamapp_shader_cache*.bin', 'steamapp_shader_cache*.toc',
                    'steamapp_merged_shader_cache.bin', 'steamapp_merged_shader_cache.toc', '*.dxvk-cache')
                $rule = New-PcCatalogRule -Base $drive -Scope ('Steam-' + $volumeId) `
                    -Relative $appDirectory.Substring($drive.Length) -Group 'Кэш шейдеров Steam' `
                    -Label ('Steam · APPID {0}' -f $appid) -MinAgeDays 30 -Patterns $patterns `
                    -Processes @('steam', 'steamwebhelper', 'GameOverlayUI', 'fossilize_replay')
                $rule | Add-Member -NotePropertyName QuarantineParent -NotePropertyValue $library
                $rule
            }
        }
    }
}
