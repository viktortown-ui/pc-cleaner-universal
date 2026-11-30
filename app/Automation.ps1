function Get-PcAutomationEntryPath {
    param([Parameter(Mandatory)][string]$EntryScript)

    if ($EntryScript -notmatch '^[A-Za-z]:\\' -or $EntryScript -match '[%"\x00-\x1f]' -or $EntryScript.Substring(2).Contains(':')) {
        throw 'Для расписания нужен полный локальный путь к скрипту без знака процента.'
    }
    $entry = [IO.Path]::GetFullPath($EntryScript)
    $parent = [IO.Path]::GetDirectoryName($entry)
    $profile = [Environment]::GetFolderPath([Environment+SpecialFolder]::UserProfile)
    if ([string]::IsNullOrWhiteSpace($profile) -or
        -not $entry.StartsWith(([IO.Path]::GetFullPath($profile).TrimEnd('\') + '\'), [StringComparison]::OrdinalIgnoreCase) -or
        [IO.Path]::GetExtension($entry) -ne '.ps1' -or
        -not (Test-PcSafeDirectory -Path $parent) -or
        -not [IO.File]::Exists($entry) -or
        ([IO.File]::GetAttributes($entry) -band [IO.FileAttributes]::ReparsePoint)) {
        throw 'Для расписания распакуйте комплект в обычную папку своего профиля Windows и запустите его оттуда.'
    }
    return $entry
}

function New-PcAutomationDefinition {
    param(
        [Parameter(Mandatory)][string]$EntryScript,
        [Parameter(Mandatory)][string]$UserSid
    )

    $entry = Get-PcAutomationEntryPath -EntryScript $EntryScript
    $systemDirectory = [Environment]::GetFolderPath([Environment+SpecialFolder]::System)
    $powershell = [IO.Path]::Combine($systemDirectory, 'WindowsPowerShell\v1.0\powershell.exe')
    if (-not [IO.File]::Exists($powershell)) { throw 'Штатный Windows PowerShell недоступен.' }
    $arguments = '-NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File "{0}" -AutoSafe' -f $entry
    $action = New-ScheduledTaskAction -Execute $powershell -Argument $arguments -WorkingDirectory ([IO.Path]::GetDirectoryName($entry)) -ErrorAction Stop

    $now = [datetime]::Now
    $first = $now.Date.AddDays((7 - [int]$now.DayOfWeek) % 7).AddHours(3)
    if ($first -le $now) { $first = $first.AddDays(7) }
    $trigger = New-ScheduledTaskTrigger -Weekly -DaysOfWeek Sunday -At $first -ErrorAction Stop
    # Без UTC-суффикса Планировщик использует местное время, в том числе при переходе на летнее время.
    $trigger.StartBoundary = $first.ToString("yyyy-MM-dd'T'HH:mm:ss", [Globalization.CultureInfo]::InvariantCulture)

    $principal = New-ScheduledTaskPrincipal -UserId $UserSid -LogonType Interactive -RunLevel Limited -ErrorAction Stop
    $settings = New-ScheduledTaskSettingsSet -MultipleInstances IgnoreNew -StartWhenAvailable -ExecutionTimeLimit (New-TimeSpan -Minutes 30) -ErrorAction Stop
    $description = 'PC Cleaner Universal 6. Перенос старых временных файлов и кэшей в карантин.'
    New-ScheduledTask -Action $action -Trigger $trigger -Principal $principal -Settings $settings -Description $description -ErrorAction Stop
}

function Get-PcAutomationTask {
    param([Parameter(Mandatory)][string]$UserSid)

    $name = 'PC Cleaner Universal v6 - Safe Quarantine - ' + $UserSid
    try {
        $tasks = @(Get-ScheduledTask -TaskPath '\' -TaskName $name -ErrorAction Stop)
    } catch {
        if ($_.FullyQualifiedErrorId -eq 'CmdletizationQuery_NotFound,Get-ScheduledTask') { return }
        throw
    }
    if ($tasks.Count -eq 0) { return }
    if ($tasks.Count -ne 1 -or $tasks[0].TaskPath -ne '\' -or $tasks[0].TaskName -ne $name) {
        throw 'Планировщик вернул неожиданное задание. Изменения отменены.'
    }
    $task = $tasks[0]
    $principal = [string]$task.Principal.UserId
    if ($principal -and $principal -ne $UserSid) {
        try { $principal = ([Security.Principal.NTAccount]::new($principal)).Translate([Security.Principal.SecurityIdentifier]).Value }
        catch { $principal = '' }
    }
    if ($principal -ne $UserSid) { throw 'Задача с этим именем принадлежит другой учётной записи.' }
    return $task
}

function Show-PcAutomation {
    param([Parameter(Mandatory)][string]$EntryScript)

    try {
        Import-Module ScheduledTasks -ErrorAction Stop
        $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
        try { $sid = $identity.User.Value } finally { $identity.Dispose() }
    } catch {
        Write-Host "Планировщик недоступен. Ручная очистка доступна из основного меню. $($_.Exception.Message)" -ForegroundColor Yellow
        return
    }

    $name = 'PC Cleaner Universal v6 - Safe Quarantine - ' + $sid
    while ($true) {
        Write-Host ''
        Write-Host 'Еженедельная очистка'
        Write-Host 'Старые временные файлы и кэши перемещаются в карантин.'
        Write-Host 'Запуск по воскресеньям в 03:00 по местному времени. Ваш сеанс Windows должен быть открыт.'
        Write-Host '  1 — Включить или обновить расписание'
        Write-Host '  2 — Посмотреть состояние'
        Write-Host '  3 — Удалить расписание'
        Write-Host '  0 — Назад'

        $choice = ([string](Read-Host 'Выбор')).Trim()
        if ($choice -in @('', '0')) { return }
        try {
            switch ($choice) {
                '1' {
                    $definition = New-PcAutomationDefinition -EntryScript $EntryScript -UserSid $sid
                    Write-Host ('Путь задания: {0}' -f $EntryScript)
                    Write-Host 'Если перенесёте папку программы, обновите расписание из нового места.'
                    if (([string](Read-Host 'Для подтверждения введите РАСПИСАНИЕ')).Trim() -ne 'РАСПИСАНИЕ') { break }
                    $task = Get-PcAutomationTask -UserSid $sid
                    if ($null -ne $task -and $task.State -eq 'Running') {
                        Write-Host 'Задание выполняется. Повторите после его завершения.' -ForegroundColor Yellow
                        break
                    }
                    $registration = @{ TaskPath = '\'; TaskName = $name; InputObject = $definition; ErrorAction = 'Stop' }
                    if ($null -ne $task) { $registration.Force = $true }
                    Register-ScheduledTask @registration | Out-Null
                    Write-Host 'Расписание включено.' -ForegroundColor Green
                }
                '2' {
                    $task = Get-PcAutomationTask -UserSid $sid
                    if ($null -eq $task) { Write-Host 'Расписание выключено.'; break }
                    $info = Get-ScheduledTaskInfo -TaskPath '\' -TaskName $name -ErrorAction Stop
                    $state = switch ([string]$task.State) {
                        'Ready' { 'готово' }
                        'Running' { 'выполняется' }
                        'Disabled' { 'отключено' }
                        'Queued' { 'в очереди' }
                        default { [string]$task.State }
                    }
                    Write-Host ('Состояние: {0}' -f $state)
                    if ($info.NextRunTime.Year -gt 2000) { Write-Host ('Следующий запуск: {0:g}' -f $info.NextRunTime) }
                    if ($info.LastRunTime.Year -gt 2000) {
                        Write-Host ('Последний запуск: {0:g}. Код Windows: {1}.' -f $info.LastRunTime, $info.LastTaskResult)
                    }
                    $actions = @($task.Actions)
                    $entryAction = if ($actions.Count -eq 1 -and $actions[0].Arguments -match '-File "([^"]+)" -AutoSafe$') { $Matches[1] }
                    if ($entryAction -ne $EntryScript -or -not [IO.File]::Exists($entryAction)) {
                        Write-Host 'Задание указывает на другой путь. Обновите его пунктом 1.' -ForegroundColor Yellow
                    }
                }
                '3' {
                    $task = Get-PcAutomationTask -UserSid $sid
                    if ($null -eq $task) { Write-Host 'Расписание уже выключено.'; break }
                    if (([string](Read-Host 'Для подтверждения введите ОТКЛЮЧИТЬ')).Trim() -ne 'ОТКЛЮЧИТЬ') { break }
                    $task = Get-PcAutomationTask -UserSid $sid
                    if ($null -eq $task) { Write-Host 'Расписание уже выключено.'; break }
                    if ($task.State -eq 'Running') {
                        Write-Host 'Задание выполняется. Повторите после его завершения.' -ForegroundColor Yellow
                        break
                    }
                    Unregister-ScheduledTask -TaskPath '\' -TaskName $name -Confirm:$false -ErrorAction Stop
                    Write-Host 'Расписание отключено.' -ForegroundColor Green
                }
                default { Write-Host 'Выберите номер из меню.' -ForegroundColor Yellow }
            }
        } catch {
            Write-Host "Сбой Планировщика. Ручная очистка доступна из основного меню. $($_.Exception.Message)" -ForegroundColor Yellow
        }
    }
}
