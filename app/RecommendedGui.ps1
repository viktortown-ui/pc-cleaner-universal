function Initialize-PcGuiRecommended($View) {
    $quick = @{
        Start=$View.FindName('RecommendedCleanButton'); Manual=$View.FindName('ManualCleanButton')
        Toggle=$View.FindName('MaintenanceToggle'); Review=$View.FindName('MaintenanceReviewButton')
        Status=$View.FindName('RecommendedStatus'); ScheduleStatus=$View.FindName('MaintenanceStatus')
        Vault=$View.FindName('LastQuarantineButton'); BatchIds=@(); Draft=$null; PreparedUtc=$null
        Settings=(Get-PcMaintenanceSettings); AttemptedCheck=''; Progress=$null; WeeklyScan=$false; SyncToggle=$false
    }
    $script:PcGui.Quick = $quick
    $quick.Start.Add_Click({ Start-PcGuiRecommended })
    $quick.Manual.Add_Click({ Set-PcGuiExplorerView })
    $quick.Review.Add_Click({ Open-PcGuiCleanProposal })
    $quick.Vault.Add_Click({ Show-PcGuiQuarantine $script:PcGui.Quick.BatchIds })
    $toggleChanged = {
        $quick = $script:PcGui.Quick
        if ($quick.SyncToggle) { return }
        try { $quick.Settings = Set-PcMaintenanceEnabled -Enabled ([bool]$quick.Toggle.IsChecked) }
        catch { Set-PcGuiQuickStatus $_.Exception.GetBaseException().Message }
        if (!$quick.Settings.Enabled -and $quick.WeeklyScan) { Stop-PcGuiRecommended }
        Update-PcGuiRecommendedControls
        Invoke-PcGuiMaintenanceIfDue
    }
    $quick.Toggle.Add_Checked($toggleChanged)
    $quick.Toggle.Add_Unchecked($toggleChanged)
}

function Set-PcGuiQuickStatus([string]$Message) {
    $text = $script:PcGui.Quick.Status
    $text.Text = $Message
    $text.ToolTip = $null
    $text.Visibility = if ($Message) { 'Visible' } else { 'Collapsed' }
}

function Update-PcGuiRecommendedControls {
    $quick = $script:PcGui.Quick
    if (!$quick) { return }
    $blocked = Test-PcGuiBusy @('Volumes','RecommendedPlan','DiskOverview','ManualPlan','KnownPlan','Transfer','VaultAction','ImportVault')
    $quick.Start.IsEnabled = $script:PcGui.Volumes.Count -gt 0 -and !$blocked
    $quick.Manual.IsEnabled = $null -ne $script:PcGui.Volume
    $quick.Review.Visibility = if ($quick.Draft -and $quick.Draft.Files) { 'Visible' } else { 'Collapsed' }
    $quick.Review.IsEnabled = !$blocked -and $quick.Review.Visibility -eq 'Visible'
    $quick.Vault.Visibility = if ($quick.BatchIds.Count) { 'Visible' } else { 'Collapsed' }
    $settings = $quick.Settings
    if ($quick.Toggle.IsChecked -ne $settings.Enabled) {
        $quick.SyncToggle = $true
        try { $quick.Toggle.IsChecked = $settings.Enabled }
        finally { $quick.SyncToggle = $false }
    }
    $quick.ScheduleStatus.Text = if ($settings.ReadError) { $settings.ReadError }
        elseif (!$settings.Enabled) { 'Выключено. Когда включишь, программа будет проверять при открытом окне.' }
        elseif ($quick.WeeklyScan) { 'Идёт еженедельная проверка. Предложение появится здесь.' }
        elseif ($settings.NextCheckUtc) {
            'Следующая проверка с {0} при открытом окне.' -f $settings.NextCheckUtc.ToLocalTime().ToString('dd.MM.yyyy')
        } else { 'Включено. Проверка начнётся, когда окно свободно.' }
}

function Clear-PcGuiCleanProposal {
    $quick = $script:PcGui.Quick
    if (!$quick -or !$quick.Draft) { return }
    $quick.Draft = $null
    Set-PcGuiQuickStatus 'Файлы изменились. Запусти быструю очистку, чтобы получить новый список.'
    Update-PcGuiRecommendedControls
}

function Stop-PcGuiRecommended {
    if (!(Test-PcGuiBusy @('RecommendedPlan'))) { return }
    Stop-PcGuiWork @('RecommendedPlan')
    $script:PcGui.Quick.Progress = $null
    $script:PcGui.Quick.WeeklyScan = $false
    Set-PcGuiQuickStatus 'Проверка остановлена. Нажми «Быстрая очистка», чтобы начать заново.'
}

function Start-PcGuiRecommended([switch]$Weekly) {
    $quick = $script:PcGui.Quick
    if (!$quick.Start.IsEnabled) { return }
    $quick.Draft = $null
    $quick.WeeklyScan = [bool]$Weekly
    $progress = [hashtable]::Synchronized(@{ Latest=$null })
    $quick.Progress = $progress
    $settings = Get-PcMaintenanceSettings
    if ($settings.Enabled) { $quick.AttemptedCheck = '{0}|{1:o}' -f $settings.Epoch,$settings.LastCheckUtc }
    Set-PcGuiQuickStatus 'Ищем старые временные файлы и кэш…'
    Start-PcGuiWork 'RecommendedPlan' 'RecommendedPlan' @{ Volumes=$script:PcGui.Volumes; Progress=$progress } {
        param($items,$context,$failure)
        $quick = $script:PcGui.Quick
        $quick.Progress = $null
        $quick.WeeklyScan = $false
        if ($failure -or !$items.Count) {
            Set-PcGuiQuickStatus ('Не удалось выполнить быструю проверку. ' + $failure)
            return
        }
        $quick.Settings = Get-PcMaintenanceSettings
        if ($context.Weekly -and (!$quick.Settings.Enabled -or $quick.Settings.Epoch -ne $context.Settings.Epoch)) {
            Set-PcGuiQuickStatus ''
            return
        }
        $draft = $items[0]
        $quick.Draft = $draft
        $quick.PreparedUtc = [DateTime]::UtcNow
        $status = if ($draft.Files) {
            'Файлы для переноса — {0:N0} шт. · {1}. Проверь их перед подтверждением.' -f $draft.Files,(Format-PcGuiSize $draft.Bytes)
        } else { 'Подходящих файлов для быстрой очистки не найдено. Другие кэши можно проверить через «Выбрать вручную» → «Найти кэш для очистки».' }
        if ($draft.IsPartial) { $status += ' Часть папок или файлов пропущена.' }
        Set-PcGuiQuickStatus $status
        Set-PcGuiStatus 'Быстрая проверка завершена.'
        if ($draft.Failures.Count) {
            $quick.Status.ToolTip = ($draft.Failures | Select-Object -First 5 | ForEach-Object { "$($_.Path) — $($_.Problem)" }) -join "`n"
        }
        if ($context.Settings.Enabled -and $draft.Batches.Count) {
            try { $quick.Settings = Complete-PcMaintenanceCheck -Settings $context.Settings }
            catch { $quick.ScheduleStatus.ToolTip = $_.Exception.GetBaseException().Message }
        }
        Update-PcGuiRecommendedControls
        if (!$context.Weekly -and $draft.Files) { Open-PcGuiCleanProposal }
    } @{ Settings=$settings; Weekly=[bool]$Weekly }
}

function Open-PcGuiCleanProposal {
    $quick = $script:PcGui.Quick
    if (!$quick.Review.IsEnabled -or !$quick.Draft.Files) { return }
    if ($quick.PreparedUtc -lt [DateTime]::UtcNow.AddMinutes(-30)) {
        Start-PcGuiRecommended
        return
    }
    Invoke-PcGuiBatchedReview $quick.Draft -Recommended
}

function Invoke-PcGuiMaintenanceIfDue {
    $quick = $script:PcGui.Quick
    if (!$quick -or $script:PcGui.Closing) { return }
    $quick.Settings = Get-PcMaintenanceSettings
    Update-PcGuiRecommendedControls
    if ($script:PcGui.Jobs.Count -or $script:PcGui.Vault -or $script:PcGui.Search -or $script:PcGui.ReviewOpen -or $script:PcGui.CopyVerify) { return }
    $check = '{0}|{1:o}' -f $quick.Settings.Epoch,$quick.Settings.LastCheckUtc
    if ((Test-PcMaintenanceDue -Settings $quick.Settings) -and $quick.AttemptedCheck -ne $check) {
        Start-PcGuiRecommended -Weekly
    }
}

function Update-PcGuiRecommendedProgress {
    $quick = $script:PcGui.Quick
    if (!$quick -or !$quick.Progress) { return }
    $sample = $quick.Progress['Latest']
    if (!$sample) { return }
    $message = '{0} · проверено {1:N0}' -f $sample.Message,$sample.Checked
    if ($quick.Status.Text -ne $message) {
        Set-PcGuiQuickStatus $message
        Set-PcGuiStatus $message
    }
}
