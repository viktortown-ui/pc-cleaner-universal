# Пути привязаны к известным Windows папкам текущего профиля.
function Get-PcCatalogBase {
    param([Environment+SpecialFolder]$Folder)

    $profile = [Environment]::GetFolderPath([Environment+SpecialFolder]::UserProfile)
    $directory = [Environment]::GetFolderPath($Folder)
    if ([string]::IsNullOrWhiteSpace($profile) -or [string]::IsNullOrWhiteSpace($directory)) {
        return
    }

    try {
        $profile = [IO.Path]::GetFullPath($profile).TrimEnd('\')
        $directory = [IO.Path]::GetFullPath($directory).TrimEnd('\')
        if ($profile.Length -le 2 -or
            -not $directory.StartsWith(($profile + '\'), [StringComparison]::OrdinalIgnoreCase) -or
            -not (Test-PcSafeDirectory -Path $directory)) {
            return
        }
        $directory
    } catch {
        return
    }
}

function New-PcCatalogRule {
    param(
        [string]$Base,
        [string]$Scope,
        [string]$Relative,
        [string]$Group,
        [string]$Label,
        [int]$MinAgeDays,
        [string[]]$Patterns = @('*'),
        [string[]]$Processes = @(),
        [bool]$TopLevelOnly = $false
    )

    $relativePath = $Relative.Replace('/', '\')
    $key = [Text.Encoding]::UTF8.GetBytes(($Scope + '\' + $relativePath).ToLowerInvariant())
    $sha = [Security.Cryptography.SHA256]::Create()
    try {
        $id = [BitConverter]::ToString($sha.ComputeHash($key)).Replace('-', '').ToLowerInvariant()
    } finally {
        $sha.Dispose()
    }
    [pscustomobject]@{
        Id           = $id
        Group        = $Group
        Label        = $Label
        Root         = [IO.Path]::Combine($Base, $relativePath)
        MinAgeDays   = $MinAgeDays
        Patterns     = $Patterns
        Processes    = $Processes
        TopLevelOnly = $TopLevelOnly
    }
}

function Get-PcCatalogProfiles {
    param(
        [string]$Root,
        [string]$NamePattern
    )

    if (-not (Test-PcSafeDirectory -Path $Root)) { return }
    try {
        $children = [IO.Directory]::GetDirectories($Root)
    } catch {
        return
    }
    [Array]::Sort($children, [StringComparer]::Ordinal)
    $seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($path in $children) {
        $name = [IO.Path]::GetFileName($path)
        if ($name -match $NamePattern -and (Test-PcSafeDirectory -Path $path) -and $seen.Add($name)) {
            $name
        }
    }
}

function Get-PcCleanupRules {
    [CmdletBinding()]
    param([ValidateSet('Safe', 'Deep')][string]$Profile = 'Safe')

    $local = Get-PcCatalogBase -Folder LocalApplicationData
    $roaming = Get-PcCatalogBase -Folder ApplicationData
    $cacheNames = @('Cache', 'Code Cache', 'GPUCache')
    $browserGroup = 'Кэш браузеров'
    $appsGroup = 'Кэш приложений'

    if ($local) {
        New-PcCatalogRule -Base $local -Scope Local -Relative 'Temp' -Group 'Временные файлы' `
            -Label 'Пользовательские временные файлы .tmp и .temp' -MinAgeDays 14 -Patterns @('*.tmp', '*.temp')

        $browsers = @(
            @{ Name = 'Google Chrome';  Relative = 'Google\Chrome\User Data';               Process = 'chrome' }
            @{ Name = 'Microsoft Edge'; Relative = 'Microsoft\Edge\User Data';              Process = 'msedge' }
            @{ Name = 'Яндекс Браузер';  Relative = 'Yandex\YandexBrowser\User Data';        Process = 'browser' }
            @{ Name = 'Brave';          Relative = 'BraveSoftware\Brave-Browser\User Data'; Process = 'brave' }
            @{ Name = 'Vivaldi';        Relative = 'Vivaldi\User Data';                     Process = 'vivaldi' }
            @{ Name = 'Chromium';       Relative = 'Chromium\User Data';                    Process = 'chromium' }
        )
        if ($Profile -eq 'Deep') {
            $browsers += @(
                @{ Name = 'Google Chrome Beta';   Relative = 'Google\Chrome Beta\User Data';   Process = 'chrome' }
                @{ Name = 'Google Chrome Dev';    Relative = 'Google\Chrome Dev\User Data';    Process = 'chrome' }
                @{ Name = 'Google Chrome Canary'; Relative = 'Google\Chrome SxS\User Data';    Process = 'chrome' }
                @{ Name = 'Microsoft Edge Beta';  Relative = 'Microsoft\Edge Beta\User Data';  Process = 'msedge' }
                @{ Name = 'Microsoft Edge Dev';   Relative = 'Microsoft\Edge Dev\User Data';   Process = 'msedge' }
                @{ Name = 'Microsoft Edge Canary'; Relative = 'Microsoft\Edge SxS\User Data';  Process = 'msedge' }
            )
        }

        # Профиль целиком содержит историю и учётные данные. В правила попадают только три каталога кэша.
        foreach ($browser in $browsers) {
            $profiles = [IO.Path]::Combine($local, $browser.Relative)
            foreach ($name in (Get-PcCatalogProfiles -Root $profiles -NamePattern '^(Default|Profile [0-9]+|Guest Profile|System Profile)$')) {
                foreach ($cache in $cacheNames) {
                    New-PcCatalogRule -Base $local -Scope Local -Relative "$($browser.Relative)\$name\$cache" `
                        -Group $browserGroup -Label "$($browser.Name) · $name · $cache" `
                        -MinAgeDays 7 -Processes @($browser.Process)
                }
            }
        }

        $firefox = 'Mozilla\Firefox\Profiles'
        foreach ($name in (Get-PcCatalogProfiles -Root ([IO.Path]::Combine($local, $firefox)) -NamePattern '^[^\\]+$')) {
            New-PcCatalogRule -Base $local -Scope Local -Relative "$firefox\$name\cache2" `
                -Group $browserGroup -Label "Firefox · $name · кэш страниц" -MinAgeDays 7 -Processes @('firefox')
        }
    }

    $locations = @(
        @{ Path = $local; Scope = 'Local' }
        @{ Path = $roaming; Scope = 'Roaming' }
    )
    foreach ($location in $locations) {
        if (-not $location.Path) { continue }
        if ($location.Scope -eq 'Roaming' -and $local -eq $roaming) { continue }
        foreach ($edition in @(@{ Name = 'Opera'; Folder = 'Opera Stable' }, @{ Name = 'Opera GX'; Folder = 'Opera GX Stable' })) {
            $relativeOpera = "Opera Software\$($edition.Folder)"
            if (-not (Test-PcSafeDirectory -Path ([IO.Path]::Combine($location.Path, $relativeOpera)))) { continue }
            foreach ($cache in $cacheNames) {
                New-PcCatalogRule -Base $location.Path -Scope $location.Scope -Relative "$relativeOpera\$cache" `
                    -Group $browserGroup -Label "$($edition.Name) · $cache" -MinAgeDays 7 -Processes @('opera')
            }
        }
    }

    if ($Profile -eq 'Deep' -and $local) {
        $graphics = @(
            @{ Relative = 'D3DSCache';       Label = 'DirectX Shader Cache' }
            @{ Relative = 'NVIDIA\DXCache'; Label = 'NVIDIA DirectX' }
            @{ Relative = 'NVIDIA\GLCache'; Label = 'NVIDIA OpenGL' }
            @{ Relative = 'AMD\DxCache';    Label = 'AMD DirectX' }
            @{ Relative = 'AMD\GLCache';    Label = 'AMD OpenGL' }
            @{ Relative = 'AMD\VkCache';    Label = 'AMD Vulkan' }
        )
        foreach ($cache in $graphics) {
            New-PcCatalogRule -Base $local -Scope Local -Relative $cache.Relative `
                -Group 'Графические кэши' -Label $cache.Label -MinAgeDays 30
        }
        New-PcCatalogRule -Base $local -Scope Local -Relative 'CrashDumps' -Group 'Дампы приложений' `
            -Label 'Диагностические дампы приложений' -MinAgeDays 30 -Patterns @('*.dmp', '*.dxdmp') -TopLevelOnly $true
        New-PcCatalogRule -Base $local -Scope Local -Relative 'Microsoft\Windows\Explorer' `
            -Group 'Миниатюры и значки' -Label 'Файлы кэша Проводника' -MinAgeDays 30 `
            -Patterns @('thumbcache_*.db', 'iconcache_*.db') -TopLevelOnly $true
    }

    if ($Profile -eq 'Deep' -and $roaming) {
        $apps = @(
            @{ Name = 'Discord';         Relative = 'discord';       Processes = @('discord') }
            @{ Name = 'Discord PTB';     Relative = 'discordptb';    Processes = @('discordptb') }
            @{ Name = 'Discord Canary';  Relative = 'discordcanary'; Processes = @('discordcanary') }
            @{ Name = 'Slack';           Relative = 'Slack';         Processes = @('slack') }
            @{ Name = 'Visual Studio Code'; Relative = 'Code';      Processes = @('code') }
            @{ Name = 'Cursor';          Relative = 'Cursor';        Processes = @('cursor') }
        )
        foreach ($app in $apps) {
            if (-not (Test-PcSafeDirectory -Path ([IO.Path]::Combine($roaming, $app.Relative)))) { continue }
            foreach ($cache in $cacheNames) {
                New-PcCatalogRule -Base $roaming -Scope Roaming -Relative "$($app.Relative)\$cache" `
                    -Group $appsGroup -Label "$($app.Name) · $cache" -MinAgeDays 14 -Processes $app.Processes
            }
        }
    }
}
