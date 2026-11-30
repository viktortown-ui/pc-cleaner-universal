param([Parameter(Mandatory)][string]$Package)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2

. (Join-Path $Package 'Maintenance.ps1')
$registryPath = 'Software\PC_Cleaner_MaintenanceQA_' + [Guid]::NewGuid().ToString('N')
$script:PcMaintenanceRegistryPath = $registryPath
$now = [DateTimeOffset]::new(2025, 3, 30, 3, 10, 0, [TimeSpan]::FromHours(3))

function Assert-Expectation([bool]$Condition, [string]$Message) { if (!$Condition) { throw $Message } }

try {
    $initial = Get-PcMaintenanceSettings
    Assert-Expectation (!$initial.Enabled -and !$initial.ReadError -and !$initial.LastCheckUtc -and !$initial.NextCheckUtc) 'Missing preference begins disabled'
    Assert-Expectation (!(Test-PcMaintenanceDue -Settings $initial -Now $now)) 'Disabled is never due'
    $null = Set-PcMaintenanceEnabled -Enabled $false
    $missing = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey($registryPath)
    if ($missing) { $missing.Dispose(); throw 'Read or no-op disabled unexpectedly persisted an entry' }

    $enabled = Set-PcMaintenanceEnabled -Enabled $true
    Assert-Expectation ($enabled.Enabled -and $enabled.Epoch.Length -eq 32 -and !$enabled.LastCheckUtc) 'New enabled period is unchecked'
    Assert-Expectation (Test-PcMaintenanceDue -Settings $enabled -Now $now) 'Enabled is immediately due'
    Assert-Expectation ((Set-PcMaintenanceEnabled -Enabled $true).Epoch -ceq $enabled.Epoch) 'Idempotent enable preserves current period'

    $recorded = Complete-PcMaintenanceCheck -Settings $enabled -Now $now
    Assert-Expectation ($recorded.LastCheckUtc -eq $now.ToUniversalTime() -and $recorded.LastCheckUtc.Offset.Ticks -eq 0) 'Completion persisted UTC'
    Assert-Expectation ($recorded.NextCheckUtc -eq $now.AddDays(7)) 'Next check is seven days later'
    Assert-Expectation (!(Test-PcMaintenanceDue -Settings $recorded -Now $recorded.NextCheckUtc.AddTicks(-1))) 'Not due early'
    Assert-Expectation (Test-PcMaintenanceDue -Settings $recorded -Now $recorded.NextCheckUtc) 'Due at interval boundary'
    Assert-Expectation (Test-PcMaintenanceDue -Settings $recorded -Now $now.AddDays(-1)) 'Recovers when system clock was corrected backwards'
    Assert-Expectation ((Complete-PcMaintenanceCheck -Settings $enabled -Now $now.AddDays(1)).LastCheckUtc -eq $recorded.LastCheckUtc) 'Concurrent completion from the same starting point leaves first checkpoint'

    . (Join-Path $Package 'Maintenance.ps1')
    $script:PcMaintenanceRegistryPath = $registryPath
    Assert-Expectation ((Get-PcMaintenanceSettings).LastCheckUtc -eq $recorded.LastCheckUtc) 'New module instance reloads persisted settings'
    $disabled = Set-PcMaintenanceEnabled -Enabled $false
    Assert-Expectation (!$disabled.Enabled -and !$disabled.LastCheckUtc) 'Disable clears due state'
    Assert-Expectation (!(Complete-PcMaintenanceCheck -Settings $recorded -Now $now.AddDays(1)).Enabled) 'Stale scan cannot reactivate maintenance'
    $newPeriod = Set-PcMaintenanceEnabled -Enabled $true
    Assert-Expectation ($newPeriod.Epoch -cne $recorded.Epoch -and !$newPeriod.LastCheckUtc) 'Re-enable starts new period'
    Assert-Expectation (!(Complete-PcMaintenanceCheck -Settings $recorded -Now $now.AddDays(1)).LastCheckUtc) 'Stale scan cannot advance new period'

    Write-PcMaintenancePreference 'unexpected'
    $invalid = Get-PcMaintenanceSettings
    Assert-Expectation (!$invalid.Enabled -and $invalid.ReadError -and !(Test-PcMaintenanceDue -Settings $invalid -Now $now)) 'Malformed registry value stays disabled with read error'
    $recovered = Set-PcMaintenanceEnabled -Enabled $true
    Assert-Expectation ($recovered.Enabled -and !$recovered.ReadError -and $recovered.Epoch -cne $newPeriod.Epoch) 'Explicit enable can recover a malformed value'
    Write-PcMaintenancePreference ('1|{0}|9999999999999999999' -f $recovered.Epoch)
    Assert-Expectation ((Get-PcMaintenanceSettings).ReadError.Length -gt 0) 'Out-of-range clock is reported without throwing'
    $null = Set-PcMaintenanceEnabled -Enabled $false
    Assert-Expectation (!(Get-PcMaintenanceSettings).ReadError) 'Explicit disable can recover a malformed value'
    Write-Output ('PASS maintenance settings default off, immediate and weekly due, durable reads, stale completion guards, corruption recovery, PowerShell ' + $PSVersionTable.PSVersion)
} finally {
    [Microsoft.Win32.Registry]::CurrentUser.DeleteSubKey($registryPath, $false)
}
