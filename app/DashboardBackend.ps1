function Get-PcDashboardCapacity($Volume) {
    [uint64]$total = $Volume.TotalBytes
    [uint64]$free = $Volume.FreeBytes
    $fresh = $false
    try {
        $drive = [IO.DriveInfo]::new($Volume.Root)
        $total = [uint64]$drive.TotalSize
        $free = [uint64]$drive.TotalFreeSpace
        $fresh = $true
    } catch [Management.Automation.PipelineStoppedException] { throw }
    catch { }
    if ($free -gt $total) { $free = $total }
    [pscustomobject]@{ Total=$total; Free=$free; Used=[uint64]($total - $free); Fresh=$fresh }
}

function Get-PcDashboardCategoryDescription([string]$Group) {
    switch ($Group) {
        'Временные файлы' { 'Старые файлы .tmp и .temp из временной папки профиля. Это промежуточные файлы приложений, свежие и занятые экземпляры пропускаются.' }
        'Кэш браузеров' { 'Сохранённые копии страниц, картинок и других данных сайтов. При следующем открытии браузер может загрузить часть данных заново.' }
        'Кэш приложений' { 'Промежуточные данные распознанных приложений, например Discord, Slack и редакторов кода. Часть данных создастся или загрузится заново.' }
        'Графические кэши' { 'Подготовленные данные графики DirectX, NVIDIA и AMD. Программы пересоберут кэш, поэтому первый запуск может занять больше времени.' }
        'Дампы приложений' { 'Файлы для разбора старых сбоев приложений. После окончательного удаления эти файлы будут недоступны для диагностики.' }
        'Миниатюры и значки' { 'Сохранённые картинки и значки Проводника. Windows заново создаст их при просмотре папок.' }
        'Кэш шейдеров Steam' { 'Ранее подготовленные шейдеры в библиотеках Steam. После очистки игра может пересобрать их при первом запуске.' }
        default { 'Служебные файлы из известных папок. Точные пути и размеры можно проверить в плане.' }
    }
}

function Get-PcDashboardCategories($Plan, [object[]]$Rules) {
    $sources = @{}
    foreach ($source in $Plan.Sources) { $sources[$source.Id] = $source }
    $lastChecked = if ($Plan.IsLimited -and $Plan.Sources.Count) { $Plan.Sources[-1].Id } else { $null }

    $categories = foreach ($category in ($Rules | Group-Object Group)) {
        [long]$size = 0
        [long]$files = 0
        [long]$recent = 0
        [long]$skipped = 0
        $missing = $running = $unavailable = $unmeasured = $measured = 0
        $limited = $false
        foreach ($rule in $category.Group) {
            if (!$sources.ContainsKey($rule.Id)) { $unmeasured++; continue }
            $source = $sources[$rule.Id]
            $size += $source.Bytes
            $files += $source.Files
            $recent += $source.Recent
            $skipped += $source.Skipped
            switch ($source.State) {
                'Готово' {
                    $measured++
                    if ($source.Id -eq $lastChecked) { $limited = $true }
                }
                'Папка отсутствует' { $missing++ }
                'Приложение запущено' { $running++ }
                default { $unavailable++ }
            }
        }
        if ($missing -eq $category.Count) { continue }
        $partial = $running -gt 0 -or $unavailable -gt 0 -or $unmeasured -gt 0 -or $skipped -gt 0 -or $limited
        $state = [Collections.Generic.List[string]]::new()
        if ($limited -or $unmeasured) { $state.Add('Лимит обзора') }
        if ($running) { $state.Add('Приложения запущены') }
        if ($unavailable) { $state.Add('Источники недоступны') }
        if ($skipped -and !$unavailable) { $state.Add('Некоторые объекты пропущены') }
        if (!$state.Count) {
            if ($files) { $state.Add('Проверено') }
            elseif ($recent) { $state.Add('Найдены только свежие файлы') }
            else { $state.Add('Подходящих файлов нет') }
        }
        [pscustomobject]@{
            Name=$category.Name; Bytes=$size; Files=$files; Description=(Get-PcDashboardCategoryDescription $category.Name)
            State=($state.ToArray() -join ' · '); RuleIds=[string[]]@($category.Group | ForEach-Object Id)
            HasSize=($files -gt 0 -or ($measured -gt 0 -and !$partial)); IsPartial=$partial; Recent=$recent; Skipped=$skipped
        }
    }
    $categories | Sort-Object @{ Expression='HasSize'; Descending=$true }, @{ Expression='Bytes'; Descending=$true }, Name
}

function Invoke-PcGuiDiskOverview($Request) {
    $volume = $Request.Volume
    if (!$volume -or $volume.Root -notmatch '^[A-Z]:\\$') { throw 'Выбери локальный диск для обзора.' }
    $root = $volume.Root
    if ($volume.VolumeId -and (Get-PcLiveVolumeId $root) -ne $volume.VolumeId) { throw 'Диск изменился. Выбери его заново.' }
    $progress = if ($Request -is [Collections.IDictionary]) { $Request['Progress'] }
                elseif ($Request.PSObject.Properties['Progress']) { $Request.Progress }
    $notes = [Collections.Generic.List[string]]::new()
    $notes.Add('Доля папки рассчитана от занятого места по данным Windows. Размеры файлов логические, поэтому доли могут отличаться от фактического места на диске.')
    $folderReport = $null
    $plan = $null
    $rules = @()
    $categories = @()
    $partial = $false

    function Publish-PcDashboardProgress([string]$Phase, [long]$Checked, [string]$CurrentPath, [string]$Message) {
        if ($null -ne $progress) {
            $progress['Latest'] = [pscustomobject]@{ Phase=$Phase; Checked=$Checked; CurrentPath=$CurrentPath; Message=$Message }
        }
    }

    try {
        Publish-PcDashboardProgress 'Folders' 0 $root 'Измеряем папки на диске…'
        $folderReport = Get-PcFolderBreakdown -Path $root -MaxSeconds 12 -MaxEntries 200000 -MaxChildren 12000 -OnProgress {
            param($sample)
            Publish-PcDashboardProgress 'Folders' $sample.Checked $sample.CurrentPath 'Измеряем папки на диске…'
        }
        if ($folderReport.IsPartial) {
            $partial = $true
            $notes.Add(('Размеры папок рассчитаны частично. Проверено {0:N0} объектов, пропущено {1:N0} объектов или ветвей.' -f
                $folderReport.Checked,$folderReport.Skipped))
        }
    } catch [Management.Automation.PipelineStoppedException] { throw }
    catch {
        $partial = $true
        $notes.Add(('Не удалось прочитать папки на диске. {0}' -f $_.Exception.GetBaseException().Message))
    }

    if ($volume.CanClean -and $volume.VolumeId) {
        try {
            Publish-PcDashboardProgress 'Cache' 0 $root 'Проверяем известные кэши и временные файлы…'
            $rules = @(Get-PcGuiKnownRules $volume)
            if ($rules.Count) {
                $plan = New-PcCleanupPlan -Volume $volume -Rules $rules -MaxSeconds 35 -OnProgress {
                    param($label,$checked)
                    Publish-PcDashboardProgress 'Cache' $checked $root ('Проверяем {0}…' -f $label)
                }
                $categories = @(Get-PcDashboardCategories $plan $rules)
                if ($plan.IsLimited) {
                    $partial = $true
                    $notes.Add('Проверка кэшей достигла лимита обзора. В план входят только файлы, которые удалось проверить.')
                }
                if (@($categories | Where-Object IsPartial).Count) {
                    $partial = $true
                    $notes.Add('Часть известных источников или файлов пропущена. Причины указаны в строках категорий.')
                }
                if (!$categories.Count -and !$plan.IsLimited) { $notes.Add('Распознанные папки кэша на этом диске отсутствуют.') }
            } else {
                $notes.Add('На этом диске программа не обнаружила известных источников кэша.')
            }
        } catch [Management.Automation.PipelineStoppedException] { throw }
        catch {
            $partial = $true
            $plan = $null
            $categories = @()
            $notes.Add(('Проверка известных кэшей прервана. {0}' -f $_.Exception.GetBaseException().Message))
        }
    } else {
        $notes.Add('Для этого диска доступен просмотр. Обзор известных кэшей для очистки поддерживается на локальных несъёмных томах NTFS с доступом на запись.')
    }

    $capacity = Get-PcDashboardCapacity $volume
    if (!$capacity.Fresh) { $notes.Add('Ёмкость диска взята из последнего списка дисков Windows.') }
    if ($volume.VolumeId -and (Get-PcLiveVolumeId $root) -ne $volume.VolumeId) { throw 'Диск изменился во время обзора. Выбери его заново.' }
    $folders = @(if ($folderReport) {
        foreach ($row in ($folderReport.Rows | Where-Object Kind -eq 'Directory' | Select-Object -First 12)) {
            $share = if ($row.HasSize -and $capacity.Used -gt 0) { [double](([decimal]$row.Bytes / [decimal]$capacity.Used) * 100) }
            $state = switch ($row.Status) {
                'Protected' { 'Ссылка или облачная папка' }
                'Unavailable' { 'Недоступно' }
                'Partial' { 'Частично' }
                'Limited' { 'Лимит обзора' }
                'NotScanned' { 'Не измерено' }
                default { 'Измерено' }
            }
            [pscustomobject]@{
                Path=$row.Path; Name=$row.Name; Bytes=$row.Bytes; HasSize=$row.HasSize; IsPartial=$row.IsPartial
                CanEnter=($row.CanEnter -and $row.Status -notin @('Protected','Unavailable')); SharePercent=$share; State=$state
            }
        }
    })
    $folderChecked = if ($folderReport) { [long]$folderReport.Checked } else { [long]0 }
    $cacheChecked = if ($plan) { [long]$plan.Checked } else { [long]0 }
    Publish-PcDashboardProgress 'Done' ($folderChecked + $cacheChecked) $root 'Обзор готов.'
    [pscustomobject]@{
        Volume=$volume; Folders=$folders; Categories=$categories; Data=[pscustomobject]@{ Plan=$plan; Rules=$rules }
        IsPartial=$partial; Notes=$notes.ToArray(); TotalBytes=$capacity.Total; FreeBytes=$capacity.Free; UsedBytes=$capacity.Used
        FolderChecked=$folderChecked; CacheChecked=$cacheChecked; CacheAvailable=($null -ne $plan)
    }
}
