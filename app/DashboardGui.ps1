function Get-PcGuiDriveItem($Volume) {
    if (!$Volume) { return $null }
    return ($script:PcGui.Controls.DrivePicker.Items | Where-Object {
        $_.Volume.VolumeId -eq $Volume.VolumeId -and $_.Volume.Root -eq $Volume.Root
    } | Select-Object -First 1)
}

function Select-PcGuiDashboardVolume($Volume) {
    if (!$Volume -or !$script:PcGui.Volume -or $script:PcGui.Volume.Root -ne $Volume.Root -or
        $script:PcGui.Volume.VolumeId -ne $Volume.VolumeId) {
        $script:PcGui.CurrentPath = $null
        $script:PcGui.FolderAvailable = $false
    }
    $script:PcGui.Volume = $Volume
    $script:PcGui.AddressDriveSwitch = $true
    try { $script:PcGui.Controls.DrivePicker.SelectedItem = Get-PcGuiDriveItem $Volume }
    finally { $script:PcGui.AddressDriveSwitch = $false }
}

function Set-PcGuiVolumeSnapshot([object[]]$Volumes) {
    $previousVolume = $script:PcGui.Volume
    $script:PcGui.Volumes = @($Volumes)
    $driveItems = @(foreach ($volume in $Volumes) {
        $name = if ($volume.Label) { $volume.Label } else { 'Локальный диск' }
        [pscustomobject]@{ Title=('{0}  {1}' -f $volume.Root.TrimEnd('\'),$name); Volume=$volume }
    })
    $cards = @(foreach ($item in $driveItems) {
        $volume = $item.Volume
        $percent = if ($volume.TotalBytes -gt 0) {
            [Math]::Min(100,[Math]::Max(0,[Math]::Round(100.0 * ($volume.TotalBytes - $volume.FreeBytes) / $volume.TotalBytes,1)))
        } else { 0 }
        [pscustomobject]@{
            Title=$item.Title; Volume=$volume; FreeLabel=(Format-PcGuiSize $volume.FreeBytes)
            TotalLabel=(Format-PcGuiSize $volume.TotalBytes); UsedPercent=$percent; UsedFraction=($percent / 100.0)
        }
    })
    $next = $driveItems | Where-Object {
        $previousVolume -and $_.Volume.Root -eq $previousVolume.Root -and $_.Volume.VolumeId -eq $previousVolume.VolumeId
    } | Select-Object -First 1
    if (!$next -and $driveItems.Count) { $next = $driveItems[0] }
    $dashboard = $script:PcGui.Dashboard
    $dashboard.UpdatingVolumes = $true
    $script:PcGui.AddressDriveSwitch = $true
    try {
        $script:PcGui.Controls.DrivePicker.ItemsSource = $driveItems
        $dashboard.VolumeList.ItemsSource = $cards
        if ($next) {
            $dashboard.VolumeList.SelectedItem = $cards | Where-Object {
                $_.Volume.Root -eq $next.Volume.Root -and $_.Volume.VolumeId -eq $next.Volume.VolumeId
            } | Select-Object -First 1
            Select-PcGuiDashboardVolume $next.Volume
        } else { Select-PcGuiDashboardVolume $null }
    } finally {
        $script:PcGui.AddressDriveSwitch = $false
        $dashboard.UpdatingVolumes = $false
    }
    if ($script:PcGui.ActiveView -eq 'Dashboard') { Show-PcGuiDiskOverview }
}

function Get-PcGuiOverviewReport {
    $volume = $script:PcGui.Volume
    if (!$volume) { return $null }
    $cached = $script:PcGui.Dashboard.Reports[$volume.Root]
    if ($cached -and $cached.Volume.VolumeId -eq $volume.VolumeId) { return $cached }
    return $null
}

function Show-PcGuiDiskOverview {
    $d = $script:PcGui.Dashboard
    $volume = $script:PcGui.Volume
    $report = Get-PcGuiOverviewReport
    if (!$report) {
        $d.Folders.ItemsSource = @()
        $d.Categories.ItemsSource = @()
        $d.Summary.Text = if ($volume) { 'Выбран диск ' + $volume.Root.TrimEnd('\') } else { 'Выбрать диск пока нельзя' }
        $d.Note.Text = if ($volume) { 'Анализ покажет крупные папки и файлы, найденные по правилам очистки.' }
            else { 'Ожидаем сведения о дисках.' }
        Update-PcGuiControls
        return
    }

    $d.Folders.ItemsSource = @(foreach ($folder in $report.Folders) {
        $format = if (!$folder.HasSize) { '—' } elseif ($folder.IsPartial) { '≥ ' + (Format-PcGuiSize $folder.Bytes) }
            else { Format-PcGuiSize $folder.Bytes }
        $share = if ($null -eq $folder.SharePercent -or $folder.SharePercent -gt 100) { '—' }
            else { $(if ($folder.IsPartial) { '≥ ' }) + ('{0:0.#} %' -f $folder.SharePercent) }
        [pscustomobject]@{
            Name=$folder.Name; Path=$folder.Path; Bytes=$folder.Bytes; SizeLabel=$format
            ShareLabel=$share; State=$folder.State; CanEnter=$folder.CanEnter
        }
    })
    $d.Categories.ItemsSource = @(foreach ($category in $report.Categories) {
        $size = if (!$category.HasSize) { '—' } elseif ($category.IsPartial) { '≥ ' + (Format-PcGuiSize $category.Bytes) }
            else { Format-PcGuiSize $category.Bytes }
        [pscustomobject]@{
            Name=$category.Name; Bytes=$category.Bytes; Files=$category.Files; SizeLabel=$size
            FilesLabel=$(if ($category.HasSize) { '{0:N0}' -f $category.Files } else { '—' })
            Description=$category.Description; State=$category.State; RuleIds=$category.RuleIds
        }
    })
    $plan = $report.Data.Plan
    $d.Summary.Text = if ($report.CacheAvailable -and $plan.Files.Count) {
        'На {0} найдено для проверки {1:N0} файлов · {2}' -f $report.Volume.Root.TrimEnd('\'),$plan.Files.Count,(Format-PcGuiSize $plan.Bytes)
    } elseif ($report.CacheAvailable) { 'Для ручной проверки кэшей кандидатов пока нет' }
    else { 'Диск доступен для просмотра папок' }
    $messages = @($report.Notes)
    if (!$messages.Count) { $messages = @('Размеры папок логические. Доля рассчитана от занятого места по данным Windows.') }
    $d.Note.Text = $messages -join ' '
    Update-PcGuiControls
}

function Update-PcGuiDashboardControls {
    $d = $script:PcGui.Dashboard
    if (!$d) { return }
    $overviewBusy = Test-PcGuiBusy @('DiskOverview')
    $mutationBusy = Test-PcGuiBusy @('Transfer','VaultAction','ImportVault')
    $planBusy = Test-PcGuiBusy @('ManualPlan','KnownPlan','RecommendedPlan')
    $d.VolumeList.IsEnabled = !$overviewBusy -and !$mutationBusy
    $d.Analyze.IsEnabled = $null -ne $script:PcGui.Volume -and !$overviewBusy -and !$mutationBusy -and !$planBusy
    $d.OpenDrive.IsEnabled = $null -ne $script:PcGui.Volume
    $folder = $d.Folders.SelectedItem
    $category = $d.Categories.SelectedItem
    $d.OpenFolder.IsEnabled = $null -ne $folder -and $folder.CanEnter
    $d.Review.IsEnabled = $null -ne $category -and $category.Files -gt 0 -and !$overviewBusy -and !$mutationBusy -and !$planBusy
}

function Set-PcGuiDashboardView {
    $c = $script:PcGui.Controls
    $script:PcGui.ActiveView = 'Dashboard'
    Stop-PcGuiWork @('Folder','Sizes','Tree')
    $c.DashboardHost.Visibility = 'Visible'
    $c.ExplorerPanel.Visibility = 'Collapsed'
    $c.DashboardButton.IsEnabled = $false
    $c.ExplorerButton.IsEnabled = $null -ne $script:PcGui.Volume
    $c.SummaryText.Text = ''
    $d = $script:PcGui.Dashboard
    $d.UpdatingVolumes = $true
    try {
        if ($script:PcGui.Volume) {
            $d.VolumeList.SelectedItem = $d.VolumeList.Items | Where-Object {
                $_.Volume.VolumeId -eq $script:PcGui.Volume.VolumeId -and $_.Volume.Root -eq $script:PcGui.Volume.Root
            } | Select-Object -First 1
        }
    } finally { $d.UpdatingVolumes = $false }
    Show-PcGuiDiskOverview
    Set-PcGuiStatus 'Обзор дисков'
}

function Set-PcGuiExplorerView([string]$Target = '') {
    $volume = $script:PcGui.Volume
    if (!$volume) { return }
    $drive = Get-PcGuiDriveItem $volume
    if (!$drive) { return }
    $c = $script:PcGui.Controls
    $script:PcGui.ActiveView = 'Explorer'
    $c.DashboardHost.Visibility = 'Collapsed'
    $c.ExplorerPanel.Visibility = 'Visible'
    $c.DashboardButton.IsEnabled = $true
    $c.ExplorerButton.IsEnabled = $false
    if (!$Target -and $script:PcGui.CurrentPath -and [IO.Path]::GetPathRoot($script:PcGui.CurrentPath) -eq $volume.Root) {
        $Target = $script:PcGui.CurrentPath
    }
    Set-PcGuiDrive $drive $Target
}

function Start-PcGuiDiskOverview {
    $volume = $script:PcGui.Volume
    if (!$volume -or (Test-PcGuiBusy @('DiskOverview','ManualPlan','KnownPlan','RecommendedPlan','Transfer','VaultAction'))) { return }
    $progress = [hashtable]::Synchronized(@{ Latest=$null })
    $script:PcGui.Dashboard.Progress = $progress
    Set-PcGuiStatus ('Анализируем диск {0}…' -f $volume.Root.TrimEnd('\'))
    Start-PcGuiWork 'DiskOverview' 'DiskOverview' @{ Volume=$volume; Progress=$progress } {
        param($items,$context,$failure)
        $d = $script:PcGui.Dashboard
        $d.Progress = $null
        $active = $script:PcGui.ActiveView -eq 'Dashboard' -and $script:PcGui.Volume -and
            $script:PcGui.Volume.Root -eq $context.Root -and $script:PcGui.Volume.VolumeId -eq $context.VolumeId
        if ($failure -or !$items.Count) {
            if ($active) { Set-PcGuiStatus $(if ($failure) { $failure } else { 'Анализ не вернул результат.' }) }
            return
        }
        $report = $items[0]
        $d.Reports[$context.Root] = $report
        if ($active) {
            Show-PcGuiDiskOverview
            Set-PcGuiStatus $(if ($report.IsPartial) { 'Анализ завершён с пропусками. Подробности в обзоре.' } else { 'Анализ завершён.' })
        }
    } $volume
}

function Update-PcGuiDashboardProgress {
    $d = $script:PcGui.Dashboard
    if ($script:PcGui.ActiveView -ne 'Dashboard' -or !$d.Progress -or !(Test-PcGuiBusy @('DiskOverview'))) { return }
    $sample = $d.Progress['Latest']
    if ($sample) { Set-PcGuiStatus ('{0} · проверено {1:N0}' -f $sample.Message,$sample.Checked) }
}

function Invoke-PcGuiDashboardReview {
    $report = Get-PcGuiOverviewReport
    $category = $script:PcGui.Dashboard.Categories.SelectedItem
    if (!$report -or !$category -or $category.Files -lt 1 -or
        (Test-PcGuiBusy @('DiskOverview','KnownPlan','ManualPlan','RecommendedPlan','Transfer','VaultAction'))) { return }
    $plan = $report.Data.Plan
    if ([DateTimeOffset]::Parse($plan.CreatedUtc).UtcDateTime -lt [DateTime]::UtcNow.AddMinutes(-30)) {
        Set-PcGuiStatus 'Результат устарел. Нажми «Проверить диск» ещё раз.'
        return
    }
    $files = @($plan.Files | Where-Object Rule -in $category.RuleIds)
    if (!$files.Count) { return }
    $draft = $plan.PSObject.Copy()
    $draft.Files = $files
    $draft.Bytes = [long]($files | Measure-Object Bytes -Sum).Sum
    Invoke-PcGuiReview @{ Plan=$draft; Rules=$report.Data.Rules } $report.Volume
}

function Initialize-PcGuiDashboard($View) {
    $c = $script:PcGui.Controls
    $c.DashboardHost.Content = $View
    $d = @{
        VolumeList=$View.FindName('DashVolumeList'); Analyze=$View.FindName('DashAnalyzeButton')
        OpenDrive=$View.FindName('DashOpenDriveButton'); Folders=$View.FindName('DashFoldersGrid')
        OpenFolder=$View.FindName('DashOpenFolderButton'); Categories=$View.FindName('DashCategoriesGrid')
        Review=$View.FindName('DashReviewButton'); Note=$View.FindName('DashNote'); Summary=$View.FindName('DashSummary')
        UpdatingVolumes=$false; Progress=$null; Reports=@{}
    }
    $script:PcGui.Dashboard = $d
    $c.DashboardButton.Add_Click({ Set-PcGuiDashboardView })
    $c.ExplorerButton.Add_Click({ Set-PcGuiExplorerView })
    $d.VolumeList.Add_SelectionChanged({
        if ($script:PcGui.Dashboard.UpdatingVolumes -or $script:PcGui.ActiveView -ne 'Dashboard') { return }
        $selected = $script:PcGui.Dashboard.VolumeList.SelectedItem
        if ($selected) {
            Select-PcGuiDashboardVolume $selected.Volume
            Show-PcGuiDiskOverview
        }
    })
    $d.Analyze.Add_Click({ Start-PcGuiDiskOverview })
    $d.OpenDrive.Add_Click({ Set-PcGuiExplorerView $script:PcGui.Volume.Root })
    $d.OpenFolder.Add_Click({ Set-PcGuiExplorerView $script:PcGui.Dashboard.Folders.SelectedItem.Path })
    $d.Folders.Add_SelectionChanged({ Update-PcGuiDashboardControls })
    $d.Folders.Add_MouseDoubleClick({
        $selected = $script:PcGui.Dashboard.Folders.SelectedItem
        if ($selected -and $selected.CanEnter) { Set-PcGuiExplorerView $selected.Path }
    })
    $d.Categories.Add_SelectionChanged({ Update-PcGuiDashboardControls })
    $d.Categories.Add_MouseDoubleClick({ Invoke-PcGuiDashboardReview })
    $d.Review.Add_Click({ Invoke-PcGuiDashboardReview })
    Initialize-PcGuiRecommended $View
    Set-PcGuiDashboardView
}

function Update-PcGuiAfterDiskChanges([string[]]$Roots) {
    if (!$Roots.Count) { return }
    $d = $script:PcGui.Dashboard
    Clear-PcGuiCleanProposal
    Stop-PcGuiWork @('DiskOverview')
    $d.Progress = $null
    foreach ($root in $Roots) { $d.Reports.Remove($root) }
    if ($script:PcGui.ActiveView -eq 'Dashboard') { Show-PcGuiDiskOverview }
    elseif ($script:PcGui.CurrentPath -and [IO.Path]::GetPathRoot($script:PcGui.CurrentPath) -in $Roots) {
        Set-PcGuiFolder $script:PcGui.CurrentPath
    }
    Start-PcGuiWork 'DashboardVolumes' 'Volumes' @{} {
        param($items,$context,$failure)
        if (!$failure -and $items.Count) { Set-PcGuiVolumeSnapshot $items }
    }
}
