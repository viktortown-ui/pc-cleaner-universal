function Get-PcDeepRelativePath([string]$Path, [string]$Base) {
    if (!$Base) { return }
    $prefix = $Base.TrimEnd('\') + '\'
    if ($Path.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase)) {
        $Path.Substring($prefix.Length)
    }
}

function Get-PcGuiDeepRules([object[]]$Volumes) {
    $catalog = @(Get-PcCleanupRules -Profile Deep)
    $seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($rule in (Get-PcGuiRecommendedRules -CatalogRules $catalog)) {
        if ($seen.Add($rule.Root)) { $rule }
    }

    $local = Get-PcCatalogBase -Folder LocalApplicationData
    $roaming = Get-PcCatalogBase -Folder ApplicationData
    $hex = '[0-9a-f]'
    # Chromium/Electron use cache block files, external records and hash-named entries.
    $chromiumFiles = @('data_[0-9]', 'index', 'the-real-index', ('f_' + ($hex * 6)), (($hex * 16) + '_[0-9s]'))
    $chromiumRoots = '^(?:Google\\Chrome(?: Beta| Dev| SxS)?|Microsoft\\Edge(?: Beta| Dev| SxS)?|Yandex\\YandexBrowser|BraveSoftware\\Brave-Browser|Vivaldi|Chromium)\\User Data\\(?:Default|Profile [0-9]+|Guest Profile|System Profile)\\(?:Cache|Code Cache|GPUCache)$'
    $operaRoots = '^Opera Software\\Opera (?:Stable|GX Stable)\\(?:Cache|Code Cache|GPUCache)$'
    $appRoots = '^(?:discord(?:ptb|canary)?|Slack|Code|Cursor)\\(?:Cache|Code Cache|GPUCache)$'
    foreach ($rule in $catalog) {
        if ($seen.Contains($rule.Root)) { continue }
        $localPath = Get-PcDeepRelativePath $rule.Root $local
        $roamingPath = Get-PcDeepRelativePath $rule.Root $roaming
        $reason = ''
        $patterns = @()
        if ($rule.Group -eq 'Графические кэши' -and $rule.MinAgeDays -ge 30 -and
            $localPath -in @('NVIDIA\DXCache','NVIDIA\GLCache','AMD\DxCache','AMD\GLCache','AMD\VkCache')) {
            $patterns = @('*.bin', '*.toc', '*.cache', '*.nvph')
            $reason = 'Старые скомпилированные шейдеры. Драйвер пересоздаст их по мере необходимости.'
        } elseif ($rule.Group -eq 'Миниатюры и значки' -and $rule.MinAgeDays -ge 30 -and $rule.TopLevelOnly -and
            $localPath -eq 'Microsoft\Windows\Explorer') {
            $patterns = @('thumbcache_*.db', 'iconcache_*.db')
            $reason = 'Старые миниатюры и значки. Проводник построит их заново при открытии папок.'
        } elseif ($rule.Group -eq 'Кэш браузеров' -and $rule.MinAgeDays -ge 7 -and $rule.Processes.Count) {
            if ($localPath -match '^Mozilla\\Firefox\\Profiles\\[^\\]+\\cache2$') {
                $patterns = @($hex * 40)
            } elseif ($localPath -match $chromiumRoots -or $localPath -match $operaRoots -or $roamingPath -match $operaRoots) {
                $patterns = $chromiumFiles
            }
            $reason = 'Файлы дискового кэша закрытого браузера. Они загружаются или создаются заново.'
        } elseif ($rule.Group -eq 'Кэш приложений' -and $rule.MinAgeDays -ge 14 -and $rule.Processes.Count -and
            $roamingPath -match $appRoots) {
            $patterns = $chromiumFiles
            $reason = 'Промежуточные файлы кэша закрытого приложения. Оно создаст их заново по мере необходимости.'
        }
        if (!$patterns.Count) { continue }
        # Preserve any tighter filename constraints already imposed by the catalog.
        $allowed = @($patterns | Where-Object { '*' -in $rule.Patterns -or $_ -in $rule.Patterns })
        if (!$allowed.Count -or !$seen.Add($rule.Root)) { continue }
        $candidate = $rule.PSObject.Copy()
        $candidate.Patterns = [string[]]$allowed
        $candidate | Add-Member -NotePropertyName Reason -NotePropertyValue $reason -PassThru
    }

    $cleanVolumes = @($Volumes | Where-Object { $_ -and $_.CanClean -and $_.VolumeId -and $_.Root -match '^[A-Z]:\\$' })
    if (!$cleanVolumes.Count) { return }
    $steamFiles = @('steam_pipeline_cache.foz', 'steamapp_pipeline_cache.foz', 'steamapp_shader_cache*.bin',
        'steamapp_shader_cache*.toc', 'steamapp_merged_shader_cache.bin', 'steamapp_merged_shader_cache.toc')
    foreach ($rule in (Get-PcExtraCleanupRules -Profile Deep -Volumes @($cleanVolumes | ForEach-Object { $_.Root }) -VolumeInventory $cleanVolumes)) {
        if ($rule.Group -ne 'Кэш шейдеров Steam' -or $rule.MinAgeDays -lt 30 -or !$rule.Processes.Count -or
            !$rule.PSObject.Properties['QuarantineParent'] -or !$rule.QuarantineParent) { continue }
        $steamRoot = [IO.Path]::Combine($rule.QuarantineParent, 'steamapps\shadercache')
        $appIdPath = Get-PcDeepRelativePath $rule.Root $steamRoot
        $patterns = @($rule.Patterns | Where-Object { $_ -in $steamFiles })
        if ($appIdPath -notmatch '^[1-9][0-9]{0,9}$' -or !$patterns.Count -or !$seen.Add($rule.Root)) { continue }
        $candidate = $rule.PSObject.Copy()
        $candidate.Patterns = [string[]]$patterns
        $candidate | Add-Member -NotePropertyName Reason -NotePropertyValue 'Старые файлы шейдеров в библиотеке Steam. При следующем запуске игры кэш может перестроиться.' -PassThru
    }
}

function Invoke-PcGuiDeepPlan($Request) {
    Invoke-PcGuiRecommendedPlan $Request -Mode Deep
}
