$script:PcMaintenanceRegistryPath = 'Software\PC Cleaner Universal'
$script:PcMaintenanceValueName = 'MaintenancePreference'
$script:PcMaintenanceInterval = [TimeSpan]::FromDays(7)

function New-PcMaintenanceSettings {
    param([bool]$Enabled = $false, [string]$Epoch = '', [Nullable[DateTimeOffset]]$LastCheckUtc, [string]$ReadError = '')

    [pscustomobject]@{
        Enabled = $Enabled
        Epoch = $Epoch
        LastCheckUtc = $LastCheckUtc
        NextCheckUtc = if ($null -ne $LastCheckUtc) { $LastCheckUtc.Add($script:PcMaintenanceInterval) } else { $null }
        ReadError = $ReadError
    }
}

function Get-PcMaintenanceSettings {
    try {
        $key = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey($script:PcMaintenanceRegistryPath)
        if (!$key) { return (New-PcMaintenanceSettings) }
        try { $raw = $key.GetValue($script:PcMaintenanceValueName, $null, [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames) }
        finally { $key.Dispose() }

        if ($null -eq $raw -or ($raw -is [string] -and $raw -ceq '0')) { return (New-PcMaintenanceSettings) }
        if ($raw -is [string] -and $raw -cmatch '^1\|([a-f0-9]{32})\|([0-9]{1,19})$') {
            $epoch = $Matches[1]
            [long]$ticks = 0
            if ([long]::TryParse($Matches[2], [ref]$ticks) -and
                $ticks -le [DateTimeOffset]::MaxValue.Subtract($script:PcMaintenanceInterval).Ticks) {
                $checked = if ($ticks) { [DateTimeOffset]::new($ticks, [TimeSpan]::Zero) } else { $null }
                return (New-PcMaintenanceSettings -Enabled $true -Epoch $epoch -LastCheckUtc $checked)
            }
        }
        return (New-PcMaintenanceSettings -ReadError 'Настройка еженедельной проверки повреждена. Её можно сохранить заново.')
    } catch {
        return (New-PcMaintenanceSettings -ReadError ('Не удалось прочитать настройку проверки. ' + $_.Exception.GetBaseException().Message))
    }
}

function Invoke-PcMaintenanceSettingsUpdate([scriptblock]$Update) {
    $sid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    $mutex = [Threading.Mutex]::new($false, ('Global\PC_Cleaner_Maintenance_' + $sid))
    $taken = $false
    try {
        try { $taken = $mutex.WaitOne(2000) } catch [Threading.AbandonedMutexException] { $taken = $true }
        if (!$taken) { throw 'Другое окно PC Cleaner сохраняет настройку проверки. Повтори попытку.' }
        & $Update
    } finally {
        if ($taken) { $mutex.ReleaseMutex() }
        $mutex.Dispose()
    }
}

function Write-PcMaintenancePreference([string]$Preference) {
    $key = [Microsoft.Win32.Registry]::CurrentUser.CreateSubKey($script:PcMaintenanceRegistryPath)
    if (!$key) { throw 'Не удалось открыть настройки проверки для записи.' }
    try { $key.SetValue($script:PcMaintenanceValueName, $Preference, [Microsoft.Win32.RegistryValueKind]::String) }
    finally { $key.Dispose() }
}

function Set-PcMaintenanceEnabled {
    param([Parameter(Mandatory)][bool]$Enabled)

    Invoke-PcMaintenanceSettingsUpdate {
        $current = Get-PcMaintenanceSettings
        if ($current.Enabled -eq $Enabled -and !$current.ReadError) { return $current }

        if ($Enabled) {
            $epoch = [Guid]::NewGuid().ToString('N')
            Write-PcMaintenancePreference ('1|{0}|0' -f $epoch)
            return (New-PcMaintenanceSettings -Enabled $true -Epoch $epoch)
        }
        Write-PcMaintenancePreference '0'
        return (New-PcMaintenanceSettings)
    }
}

function Test-PcMaintenanceDue {
    param([Parameter(Mandatory)]$Settings, [DateTimeOffset]$Now = [DateTimeOffset]::UtcNow)

    return ($Settings.Enabled -and !$Settings.ReadError -and
        (!$Settings.NextCheckUtc -or $Now -ge $Settings.NextCheckUtc -or $Now -lt $Settings.LastCheckUtc))
}

function Complete-PcMaintenanceCheck {
    param([Parameter(Mandatory)]$Settings, [DateTimeOffset]$Now = [DateTimeOffset]::UtcNow)

    Invoke-PcMaintenanceSettingsUpdate {
        $current = Get-PcMaintenanceSettings
        if (!$Settings.Enabled -or !$current.Enabled -or $current.Epoch -cne $Settings.Epoch -or
            $current.LastCheckUtc -ne $Settings.LastCheckUtc) { return $current }

        $utc = $Now.ToUniversalTime()
        $ticks = $utc.Ticks.ToString([Globalization.CultureInfo]::InvariantCulture)
        Write-PcMaintenancePreference ('1|{0}|{1}' -f $current.Epoch, $ticks)
        return (New-PcMaintenanceSettings -Enabled $true -Epoch $current.Epoch -LastCheckUtc $utc)
    }
}
