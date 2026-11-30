[CmdletBinding(DefaultParameterSetName='Interactive')]
param(
    [Parameter(Mandatory, ParameterSetName='Scan')][switch]$Scan,
    [Parameter(ParameterSetName='Scan')][switch]$Deep,
    [Parameter(ParameterSetName='Scan')][string]$Drive,
    [Parameter(Mandatory, ParameterSetName='Inventory')][string]$InventoryPath,
    [Parameter(Mandatory, ParameterSetName='Auto')][switch]$AutoSafe,
    [Parameter(Mandatory, ParameterSetName='Check')][switch]$SelfCheck
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2.0
$script:PcVersion = '6.7'
$script:PcEntryScript = $PSCommandPath
$script:PcProgramRoot = $PSScriptRoot

function Format-PcSize([long]$Bytes) {
    $value = [math]::Abs([double]$Bytes)
    if ($value -ge 1TB) { return ('{0:N2} ТБ' -f ($Bytes / 1TB)) }
    if ($value -ge 1GB) { return ('{0:N2} ГБ' -f ($Bytes / 1GB)) }
    if ($value -ge 1MB) { return ('{0:N2} МБ' -f ($Bytes / 1MB)) }
    if ($value -ge 1KB) { return ('{0:N2} КБ' -f ($Bytes / 1KB)) }
    return ('{0} Б' -f $Bytes)
}

function Show-PcPlan($Plan) {
    $present = @($Plan.Sources | Where-Object { $_.State -ne 'Папка отсутствует' })
    if ($present.Count) {
        $present | Group-Object Group | ForEach-Object {
            $group = $_
            [pscustomobject]@{
                'Категория' = $group.Name
                'Файлов' = [long]($group.Group | Measure-Object Files -Sum).Sum
                'Размер' = Format-PcSize ([long]($group.Group | Measure-Object Bytes -Sum).Sum)
                'Свежих' = [long]($group.Group | Measure-Object Recent -Sum).Sum
                'Пропущено' = [long]($group.Group | Measure-Object Skipped -Sum).Sum
            }
        } | Format-Table -AutoSize | Out-Host
    }
    $errors = @($present | Where-Object { $_.State -ne 'Готово' })
    if ($errors.Count) {
        Write-Host 'Источники, которые пропущены:' -ForegroundColor DarkYellow
        $errors | ForEach-Object { Write-Host ('  {0} — {1}' -f $_.Label, $_.State) }
    }
    Write-Host ('В плане {0} файлов на {1}. Проверено объектов {2}.' -f $Plan.Files.Count, (Format-PcSize $Plan.Bytes), $Plan.Checked) -ForegroundColor Cyan
    if ($Plan.IsLimited) {
        Write-Host 'Сканирование достигло лимита. План содержит только обработанную часть.' -ForegroundColor Yellow
    }
    if ($Plan.IsManual) {
        foreach ($skip in $Plan.ManualSkipped) { Write-Host ('  {0} — {1}' -f $skip.Path, $skip.Problem) -ForegroundColor Yellow }
    }
}

function Show-PcVolumes {
    param([object[]]$Volumes = @(Get-PcLocalVolumes))
    for ($i = 0; $i -lt $Volumes.Count; $i++) {
        $volume = $Volumes[$i]
        $label = if ($volume.Label) { $volume.Label } else { '(без метки)' }
        $mode = if ($volume.CanClean) { 'анализ и очистка' } else { 'только просмотр' }
        Write-Host ('  {0,2}  {1}  {2}  {3}  свободно {4} из {5}  ·  {6}' -f ($i+1), $volume.Root,
            $label, $volume.FileSystem, (Format-PcSize $volume.FreeBytes), (Format-PcSize $volume.TotalBytes), $mode)
    }
}

function Select-PcVolume([switch]$ForCleaning) {
    $volumes = @(Get-PcLocalVolumes)
    if (!$volumes.Count) { Write-Host 'Доступные локальные диски не найдены.' -ForegroundColor Yellow; return }
    Show-PcVolumes -Volumes $volumes
    $choice = (Read-Host 'Номер диска или Enter для возврата').Trim()
    if (!$choice) { return }
    $index = 0
    if (![int]::TryParse($choice,[ref]$index) -or $index -lt 1 -or $index -gt $volumes.Count) {
        Write-Host 'Неверный номер диска.' -ForegroundColor Yellow
        return
    }
    $volume = $volumes[$index - 1]
    if ($ForCleaning -and !$volume.CanClean) {
        Write-Host 'Очистка доступна для локальных несъёмных дисков NTFS. Для просмотра выбери пункт 5.' -ForegroundColor Yellow
        return
    }
    return $volume
}

function Get-PcRulesForVolume([string]$Profile, $Volume) {
    Get-PcCleanupRules -Profile $Profile | Where-Object { [IO.Path]::GetPathRoot($_.Root) -eq $Volume.Root }
    Get-PcExtraCleanupRules -Profile $Profile -Volumes @($Volume.Root) -VolumeInventory @($Volume)
}

function Export-PcReport([string]$Kind, $Report) {
    $state = Open-PcState
    try {
        $dir = New-PcChildDirectory $state.Path 'Reports'
        $held = [PcCleaner5.Native]::HoldDirectory($dir)
        try {
            $name = '{0}_{1}_{2}.json' -f $Kind, [DateTime]::Now.ToString('yyyy-MM-dd_HH-mm-ss'),
                [guid]::NewGuid().ToString('N').Substring(0,8)
            $path = Join-Path $dir $name
            Write-PcNewJson $path $Report
            Write-Host ('Сохранено в {0}' -f $path) -ForegroundColor Cyan
        } finally { $held.Dispose() }
    } finally { Close-PcState $state }
}

function Show-PcActionResult($Result, [string]$Action) {
    Write-Host ('{0}: {1} файлов, {2}. Пропущено: {3}.' -f $Action, $Result.Done,
        (Format-PcSize $Result.Bytes), $Result.Skipped) -ForegroundColor Cyan
    if ($Result.Batch) { Write-Host ('Партия {0}' -f $Result.Batch) }
    if ($null -ne $Result.DiskDelta) {
        Write-Host ('Свободное место по замеру Windows изменилось на {0}.' -f (Format-PcSize $Result.DiskDelta))
    }
    if ($Result.Missing -gt 0) { Write-Host ('Уже отсутствуют в партии: {0}.' -f $Result.Missing) }
    $limit = [Math]::Min($Result.Issues.Count, 6)
    for ($i = 0; $i -lt $limit; $i++) {
        Write-Host ('  {0} — {1}' -f $Result.Issues[$i].Path, $Result.Issues[$i].Problem) -ForegroundColor Yellow
    }
    if ($Result.Skipped -gt $limit) {
        Write-Host ('Остальных пропусков: {0}.' -f ($Result.Skipped - $limit)) -ForegroundColor Yellow
    }
    if ($Result.JournalWarning) { Write-Host ('Журнал оставлен полностью: {0}' -f $Result.JournalWarning) -ForegroundColor Yellow }
}

function Invoke-PcPlanMenu([ValidateSet('Safe','Analyze','Deep')][string]$Mode) {
    $volume = Select-PcVolume -ForCleaning
    if (!$volume) { return }
    $profile = if ($Mode -eq 'Safe') { 'Safe' } else { 'Deep' }
    $rules = @(Get-PcRulesForVolume $profile $volume)
    if (!$rules.Count) {
        Write-Host 'На этом диске нет известных источников очистки. Пункт 5 покажет состав папок, пункт 10 позволяет выбрать отдельные файлы.' -ForegroundColor Yellow
        return
    }
    if ($Mode -eq 'Deep') {
        $groups = @($rules | Group-Object Group)
        Write-Host 'Выбери категории для пробного сканирования. Можно указать несколько номеров через запятую.'
        for ($i = 0; $i -lt $groups.Count; $i++) {
            Write-Host ('  {0}  {1}' -f ($i + 1), $groups[$i].Name)
        }
        $inputGroups = (Read-Host 'Номера категорий или Enter для возврата').Trim()
        if (!$inputGroups) { return }
        $selected = foreach ($part in ($inputGroups -split ',')) {
            $n = 0
            if (![int]::TryParse($part.Trim(), [ref]$n) -or $n -lt 1 -or $n -gt $groups.Count) {
                Write-Host 'Неверный номер категории.' -ForegroundColor Yellow
                return
            }
            $groups[$n - 1].Name
        }
        $rules = @($rules | Where-Object { $_.Group -in $selected })
    }
    try {
        $plan = New-PcCleanupPlan -Rules $rules -Volume $volume -OnProgress {
            param($label, $checked)
            Write-Progress -Activity 'Поиск файлов' -Status ('{0} / проверено {1}' -f $label, $checked)
        }
    } finally { Write-Progress -Activity 'Поиск файлов' -Completed }
    Show-PcPlanMenu $plan $volume $rules ($Mode -ne 'Analyze')
}

function Show-PcPlanMenu($Plan, $Volume, [object[]]$Rules, [bool]$CanApply) {
    Show-PcPlan $Plan
    if (!$plan.Files.Count) { return }
    if ($plan.IsManual) {
        Write-Host 'Выбранные вручную файлы:' -ForegroundColor Cyan
        $plan.Files | ForEach-Object { Write-Host ('  {0,12}  {1}' -f (Format-PcSize $_.Bytes), $_.Path) }
    }
    while ($true) {
        Write-Host '  1  Посмотреть первые 30 путей'
        Write-Host '  2  Сохранить полный отчёт JSON'
        if ($CanApply) { Write-Host '  3  Переместить файлы в карантин' -ForegroundColor Green }
        $choice = (Read-Host 'Команда или Enter для возврата').Trim()
        switch ($choice) {
            '' { return }
            '1' {
                $plan.Files | Select-Object -First 30 | ForEach-Object {
                    Write-Host ('  {0,12}  {1}' -f (Format-PcSize $_.Bytes), $_.Path)
                }
            }
            '2' { Export-PcReport 'Plan' $plan }
            '3' {
                if (!$CanApply) { continue }
                $start = Read-Host 'Том останется занят до очистки карантина. Для переноса введи КАРАНТИН'
                if ($start.Trim() -ne 'КАРАНТИН') { return }
                $parents = if ($plan.IsManual) { @($Volume.Root, [IO.Path]::GetDirectoryName($plan.Files[0].Path)) } else {
                    @($Rules | ForEach-Object {
                        if ($_.PSObject.Properties['QuarantineParent']) { $_.QuarantineParent }
                    }) + @($Volume.Root)
                }
                $location = Initialize-PcWorkspace -Volume $Volume -Parents $parents
                $result = Use-PcWorkspace $location { Invoke-PcQuarantine -Plan $plan -Rules $Rules }
                Write-Host ('Карантин на {0} · {1}' -f $Volume.Root, $location.Path)
                Show-PcActionResult $result 'Перемещено'
                if ($result.Done -gt 0 -and $plan.IsManual) {
                    Write-Host 'Вернуть или окончательно удалить эту партию можно через пункт 4.' -ForegroundColor Green
                } elseif ($result.Done -gt 0) {
                    $erase = (Read-Host 'Чтобы сейчас освободить место, введи УДАЛИТЬ. Enter оставит файлы для восстановления').Trim()
                    if ($erase -eq 'УДАЛИТЬ') {
                        $purged = Use-PcWorkspace $location { Invoke-PcQuarantineAction -Id $result.Batch -Action Purge }
                        Show-PcActionResult $purged 'Окончательно удалено'
                    }
                }
                return
            }
            default { Write-Host 'Выбери команду из списка.' -ForegroundColor Yellow }
        }
    }
}

function Invoke-PcQuarantineMenu {
    $locations = @(Get-PcWorkspaceLocations)
    $batches = @(foreach ($location in $locations) {
        if (!$location.Path) {
            Write-Host ('{0} · {1}' -f $location.LastPath, $location.Status) -ForegroundColor Yellow
            continue
        }
        try {
            foreach ($batch in @(Use-PcWorkspace $location { Get-PcQuarantineBatches })) {
                if ($batch.Error) {
                    Write-Host ('{0} · {1}' -f $batch.Path,$batch.Error) -ForegroundColor Yellow
                    continue
                }
                if ($batch.Files -gt 0 -or $batch.Unknown -gt 0) {
                    $batch | Add-Member -MemberType NoteProperty -Name Location -Value $location -PassThru
                }
            }
        } catch { Write-Host ('{0} · {1}' -f $location.LastPath, (Get-PcErrorText $_)) -ForegroundColor Yellow }
    })
    $batches = @($batches | Sort-Object Id -Descending)
    if (!$batches.Count) { Write-Host 'Доступных партий нет.' -ForegroundColor Green }
    else { Write-Host ('Доступные партии занимают {0}.' -f (Format-PcSize ([long]($batches | Measure-Object Bytes -Sum).Sum))) }
    for ($i = 0; $i -lt $batches.Count; $i++) {
        $entry = $batches[$i]
        Write-Host ('  {0,2}  {1}  {2:dd.MM.yyyy HH:mm}  {3,6} файлов  {4,11}  {5}' -f ($i + 1),
            $entry.Location.Root, $entry.Date, $entry.Files, (Format-PcSize $entry.Bytes),
            $(if ($entry.Unknown) { '(есть посторонние записи)' } else { '' }))
    }
    Write-Host '  П  Подключить известную папку карантина после потери её записи'
    $text = (Read-Host 'Номер партии, П или Enter для возврата').Trim()
    if (!$text) { return }
    if ($text -eq 'П') {
        $path = (Read-Host 'Полный путь к папке PC_Cleaner_Quarantine_v6').Trim().Trim('"')
        if ($path) {
            $location = Import-PcWorkspaceLocation $path
            Write-Host ('Подключена папка {0}. Открой пункт 4 снова.' -f $location.Path) -ForegroundColor Green
        }
        return
    }
    $number = 0
    if (![int]::TryParse($text, [ref]$number) -or $number -lt 1 -or $number -gt $batches.Count) {
        Write-Host 'Неверный номер партии.' -ForegroundColor Yellow
        return
    }
    $batch = $batches[$number - 1]
    Write-Host $batch.Path
    Write-Host '  1  Вернуть файлы по прежним путям'
    Write-Host '  2  Окончательно удалить файлы этой партии'
    switch ((Read-Host 'Выбор или Enter для возврата').Trim()) {
        '1' {
            if ((Read-Host 'Введи ВЕРНУТЬ для подтверждения').Trim() -ne 'ВЕРНУТЬ') { return }
            $result = Use-PcWorkspace $batch.Location { Invoke-PcQuarantineAction -Id $batch.Id -Action Restore }
            Show-PcActionResult $result 'Восстановлено'
        }
        '2' {
            if ((Read-Host 'Восстановление станет невозможным. Введи УДАЛИТЬ для подтверждения').Trim() -ne 'УДАЛИТЬ') { return }
            $result = Use-PcWorkspace $batch.Location { Invoke-PcQuarantineAction -Id $batch.Id -Action Purge }
            Show-PcActionResult $result 'Окончательно удалено'
        }
    }
}

function Resolve-PcScanPath([string]$Value) {
    if (!$Value) { return "$($env:SystemDrive)\" }
    $path = [Environment]::ExpandEnvironmentVariables($Value.Trim().Trim('"'))
    if ($path -match '^[A-Za-z]:$') { $path += '\' }
    return $path
}

function Show-PcManualMenu {
    $volume = Select-PcVolume -ForCleaning
    if (!$volume) { return }
    Write-Host 'Выбери только те отдельные файлы, которые хочешь убрать. Папки целиком выбрать нельзя.'
    Write-Host '  1  Открыть окно выбора файлов'
    Write-Host '  2  Ввести полные пути по одному'
    $choice = (Read-Host 'Выбор или Enter для возврата').Trim()
    $paths = @()
    if ($choice -eq '1') {
        Add-Type -AssemblyName System.Windows.Forms
        $dialog = [Windows.Forms.OpenFileDialog]::new()
        try {
            $dialog.Title = ('Выбор отдельных файлов на диске {0}' -f $volume.Root)
            $dialog.InitialDirectory = $volume.Root
            $dialog.Multiselect = $true
            $dialog.CheckFileExists = $true
            $dialog.DereferenceLinks = $false
            $dialog.RestoreDirectory = $true
            if ($dialog.ShowDialog() -eq [Windows.Forms.DialogResult]::OK) { $paths = $dialog.FileNames }
        } finally { $dialog.Dispose() }
    } elseif ($choice -eq '2') {
        $listed = [Collections.Generic.List[string]]::new()
        while ($listed.Count -lt 200) {
            $path = (Read-Host 'Полный путь к файлу или Enter для просмотра списка').Trim().Trim('"')
            if (!$path) { break }
            $listed.Add($path)
        }
        $paths = $listed.ToArray()
    } else { return }
    if (!$paths.Count) { return }
    $plan = New-PcManualPlan -Volume $volume -Paths $paths
    Show-PcPlanMenu $plan $volume @() $true
}

function Show-PcInventoryMenu {
    Write-Host '  1  Состав папки с переходом внутрь'
    Write-Host '  2  Крупные папки, файлы и типы файлов'
    Write-Host '  3  Точные дубликаты по содержимому'
    $mode = (Read-Host 'Выбор [1] или 0 для возврата').Trim()
    if ($mode -eq '0') { return }
    if ($mode -notin @('','1','2','3')) { Write-Host 'Нет такого пункта.' -ForegroundColor Yellow; return }
    $volume = Select-PcVolume
    if (!$volume) { return }
    $entered = (Read-Host ('Папка или Enter для корня [{0}]' -f $volume.Root)).Trim()
    $path = if ($entered) { Resolve-PcScanPath $entered } else { $volume.Root }
    if ([IO.Path]::GetPathRoot($path) -ne $volume.Root) {
        Write-Host 'Укажи полный путь на выбранном диске.' -ForegroundColor Yellow
        return
    }
    if ($mode -in @('','1')) {
        Show-PcFolderExplorer -Path $path
        return
    }
    if ($mode -eq '3') {
        if (!$volume.CanClean) {
            Write-Host 'Точный поиск дубликатов доступен на локальных несъёмных томах NTFS.' -ForegroundColor Yellow
            return
        }
        Write-Host 'Сравниваются файлы от 1 МБ. Проверка может занять около минуты.'
        $report = Get-PcDuplicates -Path $path
        Write-Host ('{0} • проверено {1} • пропущено {2} • групп {3}' -f
            $report.Root, $report.FilesChecked, $report.Skipped, $report.Groups.Count)
        $report.Groups | Select-Object -First 20 | ForEach-Object {
            Write-Host ('{0} каждый, экземпляров {1}' -f (Format-PcSize $_.BytesPerFile), $_.Files.Count) -ForegroundColor Cyan
            $_.Files | Select-Object -First 12 | ForEach-Object { Write-Host "  $_" }
        }
        $kind = 'Duplicates'
    } else {
        try {
            $report = Get-PcDiskInventory -Path $path -OnProgress {
                param($progress)
                Write-Progress -Activity 'Сканирование диска' -Status ('Проверено {0} объектов' -f $progress.Entries)
            }
        } finally { Write-Progress -Activity 'Сканирование диска' -Completed }
        Write-Host ('{0} • файлов {1} • папок {2} • логический объём {3} • пропусков {4}' -f
            $report.Root, $report.Files, $report.Directories, (Format-PcSize $report.Bytes), $report.Skipped)
        foreach ($section in @(@{ Title = 'Крупнейшие папки'; Items = $report.LargestFolders },
            @{ Title = 'Крупнейшие файлы'; Items = $report.LargestFiles },
            @{ Title = 'Типы файлов'; Items = $report.FileTypes })) {
            Write-Host $section.Title -ForegroundColor Cyan
            $section.Items | Select-Object -First 12 | ForEach-Object {
                $name = if ($section.Title -eq 'Типы файлов') { if ($_.Extension) { $_.Extension } else { '(без расширения)' } } else { $_.Path }
                Write-Host ('  {0,12}  {1}' -f (Format-PcSize $_.Bytes), $name)
            }
        }
        $kind = 'Disk'
    }
    if ($report.IsPartial) { Write-Host 'Результат частичный из-за пропусков или лимита сканирования.' -ForegroundColor Yellow }
    if ((Read-Host 'Введи О для сохранения полного отчёта JSON или нажми Enter').Trim() -eq 'О') {
        Export-PcReport $kind $report
    }
}

function Show-PcMainMenu {
    while ($true) {
        Write-Host "
PC CLEANER UNIVERSAL $script:PcVersion" -ForegroundColor Cyan
        Write-Host ('На системном диске свободно {0}' -f (Format-PcSize ([IO.DriveInfo]::new("$($env:SystemDrive)\").AvailableFreeSpace)))
        Write-Host '  1  Безопасная очистка с предпросмотром'
        Write-Host '  2  Анализ всех источников без очистки' -ForegroundColor Green
        Write-Host '  3  Глубокая выборочная очистка'
        Write-Host '  4  Карантин и восстановление'
        Write-Host '  5  Диски, состав папок и дубликаты'
        Write-Host '  6  Диагностика Windows и дисков'
        Write-Host '  7  Обслуживание Windows'
        Write-Host '  8  Еженедельная автоочистка'
        Write-Host '  9  Просмотр автозагрузки'
        Write-Host ' 10  Выбрать отдельные файлы для карантина'
        Write-Host '  0  Выход'
        $choice = (Read-Host 'Выбор [2]').Trim()
        if ($choice -eq '0') { return }
        try {
            switch ($choice) {
                '1' { Invoke-PcPlanMenu Safe }
                { $_ -in @('','2') } { Invoke-PcPlanMenu Analyze }
                '3' { Invoke-PcPlanMenu Deep }
                '4' { Invoke-PcQuarantineMenu }
                '5' { Show-PcInventoryMenu }
                '6' { Show-PcDiagnostics }
                '7' { Show-PcMaintenance; continue }
                '8' { Show-PcAutomation -EntryScript $script:PcEntryScript; continue }
                '9' { Show-PcStartup }
                '10' { Show-PcManualMenu }
                default { Write-Host 'Нет такого пункта.' -ForegroundColor Yellow; continue }
            }
        } catch { Write-Host ('Операция прервана: {0}' -f (Get-PcErrorText $_)) -ForegroundColor Yellow }
        $null = Read-Host 'Enter — главное меню'
    }
}

try {
    if ($PSVersionTable.PSVersion -lt [version]'5.1') { throw 'Требуется Windows PowerShell 5.1 или PowerShell 7.' }
    if (-not ('PcCleaner6Volumes.VolumeApi' -as [type])) {
        Add-Type -Path (Join-Path $PSScriptRoot 'PcCleaner.Native.dll') -ErrorAction Stop
    }
    foreach ($module in @('Compat','Engine','Workspaces','Catalog','ExtraCatalog','Inventory','Explorer','Duplicates','Diagnostics','Automation')) {
        . (Join-Path $PSScriptRoot ($module + '.ps1'))
    }
    switch ($PSCmdlet.ParameterSetName) {
        'Check' {
            foreach ($name in @('New-PcCleanupPlan','Get-PcCleanupRules','Get-PcExtraCleanupRules','New-PcManualPlan',
                'Get-PcDiskInventory','Get-PcFolderBreakdown','Get-PcDuplicates','Show-PcDiagnostics',
                'Show-PcMaintenance','Show-PcAutomation')) {
                $null = Get-Command $name -CommandType Function
            }
            $volumes = @(Get-PcLocalVolumes)
            $bits = [IntPtr]::Size * 8
            Write-Output ('PC Cleaner Universal {0}: OK (PowerShell {1}, {2} bit, {3} local volumes)' -f
                $script:PcVersion, $PSVersionTable.PSVersion, $bits, $volumes.Count)
        }
        'Scan' {
            $profile = if ($Deep) { 'Deep' } else { 'Safe' }
            $root = if ($Drive) { Resolve-PcScanPath $Drive } else { Resolve-PcScanPath '' }
            $volume = Resolve-PcVolumeForPath -Path $root
            if (!$volume -or !$volume.CanClean -or $volume.Root -ne $root) { throw 'Укажи корень локального несъёмного диска NTFS.' }
            New-PcCleanupPlan -Rules @(Get-PcRulesForVolume $profile $volume) -Volume $volume
        }
        'Inventory' { Get-PcDiskInventory -Path (Resolve-PcScanPath $InventoryPath) }
        'Auto' {
            foreach ($volume in @(Get-PcLocalVolumes | Where-Object CanClean)) {
                $rules = @(Get-PcRulesForVolume 'Safe' $volume)
                if (!$rules.Count) { continue }
                $plan = New-PcCleanupPlan -Rules $rules -Volume $volume -MaxFiles 2000 -MaxEntries 65000 -MaxSeconds 60
                if ($plan.Files.Count) {
                    $location = Initialize-PcWorkspace -Volume $volume -Parents @($volume.Root)
                    Use-PcWorkspace $location { Invoke-PcQuarantine -Plan $plan -Rules $rules -Automatic }
                }
            }
        }
        'Interactive' { Show-PcMainMenu }
    }
} catch {
    Write-Error -Message ($_.Exception.GetBaseException().Message) -ErrorAction Continue
    exit 1
}
