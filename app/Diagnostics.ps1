function Get-PcRestartIndicators {
    $view = if ([Environment]::Is64BitOperatingSystem) {
        [Microsoft.Win32.RegistryView]::Registry64
    } else {
        [Microsoft.Win32.RegistryView]::Default
    }
    $hklm = [Microsoft.Win32.RegistryKey]::OpenBaseKey([Microsoft.Win32.RegistryHive]::LocalMachine, $view)
    try {
        $checks = [ordered]@{
            'Компоненты Windows ожидают перезагрузки' = 'SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending'
            'Центр обновления ожидает перезагрузки' = 'SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired'
        }
        foreach ($name in $checks.Keys) {
            $key = $hklm.OpenSubKey($checks[$name])
            if ($null -ne $key) {
                $key.Dispose()
                $name
            }
        }

        $session = $hklm.OpenSubKey('SYSTEM\CurrentControlSet\Control\Session Manager')
        if ($null -ne $session) {
            try {
                if (@($session.GetValue('PendingFileRenameOperations') | Where-Object { $_ }).Count -gt 0) {
                    'Запланированы операции с файлами при перезагрузке'
                }
            } finally {
                $session.Dispose()
            }
        }
    } finally {
        $hklm.Dispose()
    }
}

function Show-PcDiagnostics {
    Write-Host ''
    Write-Host 'Диагностика компьютера' -ForegroundColor Cyan
    try {
        $os = Get-CimInstance -ClassName Win32_OperatingSystem -OperationTimeoutSec 10 -ErrorAction Stop
        if ($os) {
            Write-Host ('  {0} | версия {1} | сборка {2} | {3}' -f $os.Caption, $os.Version, $os.BuildNumber, $os.OSArchitecture)
            if ($os.LastBootUpTime) {
                Write-Host ('  Последняя загрузка: {0:g}' -f $os.LastBootUpTime)
            }
        } else {
            Write-Host '  Windows не вернула сведения о версии.' -ForegroundColor Yellow
        }
    } catch {
        Write-Host ('  Сведения о Windows недоступны. {0}' -f $_.Exception.Message) -ForegroundColor Yellow
    }

    Write-Host ''
    Write-Host 'Место на локальных дисках' -ForegroundColor Cyan
    try {
        $drives = @(Get-CimInstance -ClassName Win32_LogicalDisk -Filter 'DriveType = 3' -OperationTimeoutSec 10 -ErrorAction Stop |
            Sort-Object DeviceID)
        if ($drives.Count -eq 0) { Write-Host '  Windows не вернула список дисков.' -ForegroundColor Yellow }
        foreach ($drive in $drives) {
            if ($drive.Size -gt 0 -and $null -ne $drive.FreeSpace) {
                $percent = 100 * ([double]$drive.FreeSpace / [double]$drive.Size)
                Write-Host ('  {0,-3} свободно {1:N1} из {2:N1} ГиБ ({3:N0}%)  {4}' -f
                    $drive.DeviceID, ($drive.FreeSpace / 1GB), ($drive.Size / 1GB), $percent, $drive.VolumeName)
            } else {
                Write-Host ('  {0,-3} объём недоступен' -f $drive.DeviceID) -ForegroundColor Yellow
            }
        }
    } catch {
        Write-Host ('  Сведения о месте недоступны. {0}' -f $_.Exception.Message) -ForegroundColor Yellow
    }

    Write-Host ''
    Write-Host 'Состояние накопителей по данным Windows' -ForegroundColor Cyan
    try {
        $physical = @(Storage\Get-PhysicalDisk -ErrorAction Stop | Sort-Object FriendlyName)
        if ($physical.Count -eq 0) { Write-Host '  Поставщик хранилища не вернул накопители.' -ForegroundColor Yellow }
        foreach ($disk in $physical) {
            $health = switch ([string]$disk.HealthStatus) {
                'Healthy' { 'исправен' }
                'Warning' { 'предупреждение' }
                'Unhealthy' { 'неисправен' }
                default { 'состояние неизвестно' }
            }
            $media = switch ([string]$disk.MediaType) {
                'SSD' { 'SSD' }
                'HDD' { 'HDD' }
                'SCM' { 'SCM' }
                default { 'тип неизвестен' }
            }
            $status = @($disk.OperationalStatus) -join ', '
            $color = if ($health -eq 'исправен' -and $status -eq 'OK') { 'Gray' } else { 'Yellow' }
            Write-Host ('  {0} | {1} | {2:N1} ГиБ | {3} | {4}' -f
                $disk.FriendlyName, $media, ($disk.Size / 1GB), $health, $status) -ForegroundColor $color
        }
    } catch {
        Write-Host '  Состояние накопителей недоступно в этом сеансе.' -ForegroundColor Yellow
    }

    Write-Host ''
    Write-Host 'Признаки отложенной перезагрузки' -ForegroundColor Cyan
    try {
        $restart = @(Get-PcRestartIndicators)
        if ($restart.Count -eq 0) { Write-Host '  Проверенные признаки отсутствуют.' }
        foreach ($indicator in $restart) { Write-Host ('  {0}' -f $indicator) -ForegroundColor Yellow }
    } catch {
        Write-Host ('  Проверка недоступна. {0}' -f $_.Exception.Message) -ForegroundColor Yellow
    }
}

function Show-PcStartup {
    Write-Host ''
    Write-Host 'Автозагрузка программ по данным Windows' -ForegroundColor Cyan
    Write-Host 'Полный список приложений автозагрузки доступен в Диспетчере задач. Эта проверка читает записи Win32_StartupCommand.'
    try {
        $items = @(Get-CimInstance -ClassName Win32_StartupCommand -OperationTimeoutSec 10 -ErrorAction Stop |
            Sort-Object Name, Location, User -Unique)
        if ($items.Count -eq 0) { Write-Host '  Windows не вернула записи автозагрузки.' }
        foreach ($item in $items) {
            Write-Host ('  {0}  [{1}]' -f $item.Name, $item.Location)
        }
    } catch {
        Write-Host ('  Список недоступен. {0}' -f $_.Exception.Message) -ForegroundColor Yellow
    }
}

function Invoke-PcWindowsServicing {
    param([Parameter(Mandatory)][ValidateSet('Analyze','Cleanup','Repair')][string]$Operation)

    $action = switch ($Operation) {
        'Analyze' { 'AnalyzeComponentStore' }
        'Cleanup' { 'StartComponentCleanup' }
        'Repair' { 'RestoreHealth' }
    }
    $payload = '$action = ''{0}''' -f $action
    $payload += [Environment]::NewLine + @'
$errorActionPreference = 'Stop'
try {
    $dism = [IO.Path]::Combine([Environment]::SystemDirectory, 'dism.exe')
    $sfc = [IO.Path]::Combine([Environment]::SystemDirectory, 'sfc.exe')
    if (-not [IO.File]::Exists($dism)) { throw 'DISM.exe отсутствует в системной папке Windows.' }
    if ($action -eq 'RestoreHealth' -and -not [IO.File]::Exists($sfc)) { throw 'SFC.exe отсутствует в системной папке Windows.' }

    & $dism /Online /NoRestart /Cleanup-Image ('/' + $action)
    $code = $LASTEXITCODE
    [Console]::WriteLine('Код DISM: {0}', $code)
    if ($action -eq 'RestoreHealth' -and $code -eq 0) {
        & $sfc /scannow
        $code = $LASTEXITCODE
        [Console]::WriteLine('Код SFC: {0}', $code)
    }
    if ($code -eq 3010) { [Console]::WriteLine('Windows запросила перезагрузку. Она не запустится автоматически.') }
} catch {
    [Console]::WriteLine($_.Exception.Message)
    $code = 1
}
[Console]::WriteLine('Нажми Enter, чтобы закрыть окно обслуживания.')
[void][Console]::ReadLine()
exit $code
'@
    $systemRoot = [Environment]::GetFolderPath([Environment+SpecialFolder]::Windows)
    $system = if ([Environment]::Is64BitOperatingSystem -and -not [Environment]::Is64BitProcess) {
        [IO.Path]::Combine($systemRoot, 'Sysnative')
    } else {
        [Environment]::SystemDirectory
    }
    $powershell = [IO.Path]::Combine($system, 'WindowsPowerShell\v1.0\powershell.exe')
    if (-not [IO.File]::Exists($powershell)) { throw 'Системный Windows PowerShell недоступен.' }
    $encodedCommand = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($payload))
    Write-Host 'Windows запросит права для выбранной операции. Ход работы появится в отдельном окне.' -ForegroundColor DarkGray
    $launch = @{
        FilePath = $powershell
        ArgumentList = @('-NoProfile', '-NoLogo', '-EncodedCommand', $encodedCommand)
        Verb = 'RunAs'
        WorkingDirectory = $systemRoot
        Wait = $true
        PassThru = $true
        ErrorAction = 'Stop'
    }
    $process = Start-Process @launch
    if ($process.ExitCode -eq 0) {
        Write-Host 'Операция завершилась с кодом 0. Подробности были в выводе Windows.' -ForegroundColor Green
    } elseif ($process.ExitCode -eq 3010) {
        Write-Host 'Windows запросила перезагрузку. Выбери удобное время.' -ForegroundColor Yellow
    } else {
        Write-Host ('Windows вернула код {0}. Подробности были в окне обслуживания.' -f $process.ExitCode) -ForegroundColor Yellow
    }
}

function Show-PcMaintenance {
    while ($true) {
        Write-Host ''
        Write-Host 'Обслуживание Windows' -ForegroundColor Cyan
        Write-Host '  1  Открыть «Память устройства» в параметрах Windows'
        Write-Host '  2  Открыть корзину'
        Write-Host '  3  Анализ хранилища компонентов Windows'
        Write-Host '  4  Очистка устаревших компонентов Windows'
        Write-Host '  5  Восстановление системных файлов Windows'
        Write-Host '  0  Назад'

        $choice = ([string](Read-Host 'Выбор')).Trim()
        try {
            switch ($choice) {
                '' { return }
                '0' { return }
                '1' {
                    Start-Process -FilePath 'ms-settings:storagesense' -ErrorAction Stop
                }
                '2' {
                    $windows = [Environment]::GetFolderPath([Environment+SpecialFolder]::Windows)
                    $explorer = [IO.Path]::Combine($windows, 'explorer.exe')
                    Start-Process -FilePath $explorer -ArgumentList 'shell:RecycleBinFolder' -ErrorAction Stop
                }
                '3' { Invoke-PcWindowsServicing -Operation Analyze }
                '4' {
                    Write-Host 'DISM удалит устаревшие компоненты Windows. Освобождённое место зависит от состояния системы.'
                    if (([string](Read-Host 'Для запуска введи КОМПОНЕНТЫ')).Trim() -ceq 'КОМПОНЕНТЫ') {
                        Invoke-PcWindowsServicing -Operation Cleanup
                    } else {
                        Write-Host 'Очистка компонентов отменена.' -ForegroundColor DarkGray
                    }
                }
                '5' {
                    Write-Host 'DISM проверит и восстановит хранилище компонентов. Windows может обратиться к Центру обновления.'
                    Write-Host 'После успешного DISM проверка SFC восстановит повреждённые системные файлы, если найдёт их.'
                    if (([string](Read-Host 'Для запуска введи ВОССТАНОВИТЬ')).Trim() -ceq 'ВОССТАНОВИТЬ') {
                        Invoke-PcWindowsServicing -Operation Repair
                    } else {
                        Write-Host 'Восстановление отменено.' -ForegroundColor DarkGray
                    }
                }
                default { Write-Host 'Выбери цифру из меню.' -ForegroundColor Yellow }
            }
        } catch {
            Write-Host ('Действие не запущено. {0}' -f $_.Exception.Message) -ForegroundColor Yellow
        }
    }
}
