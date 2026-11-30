[CmdletBinding()]
param([switch]$SelfCheck)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2

function Import-PcGuiWindow([string]$Name) {
    $stream = [IO.File]::OpenRead((Join-Path $PSScriptRoot $Name))
    try { return [Windows.Markup.XamlReader]::Load($stream) } finally { $stream.Dispose() }
}

function Format-PcGuiSize([long]$Bytes) {
    if ($Bytes -ge 1TB) { return '{0:0.##} ТБ' -f ($Bytes / 1TB) }
    if ($Bytes -ge 1GB) { return '{0:0.##} ГБ' -f ($Bytes / 1GB) }
    if ($Bytes -ge 1MB) { return '{0:0.##} МБ' -f ($Bytes / 1MB) }
    if ($Bytes -ge 1KB) { return '{0:0.##} КБ' -f ($Bytes / 1KB) }
    return '{0} Б' -f $Bytes
}

function Set-PcGuiStatus([string]$Text) { $script:PcGui.Controls.StatusText.Text = $Text }

function Show-PcGuiMessage([string]$Text, [string]$Title = 'PC Cleaner',
                           [Windows.MessageBoxImage]$Icon = [Windows.MessageBoxImage]::Information) {
    $owner = if ($script:PcGui.Vault) { $script:PcGui.Vault.Window }
        elseif ($script:PcGui.Search) { $script:PcGui.Search.Window }
        else { $script:PcGui.Window }
    [void][Windows.MessageBox]::Show($owner,$Text,$Title,[Windows.MessageBoxButton]::OK,$Icon)
}

function Start-PcGuiWork([string]$Lane, [string]$Operation, $Request, [scriptblock]$Completion, $Context = $null) {
    $runner = [PowerShell]::Create()
    try {
        $runner.RunspacePool = $script:PcGui.Pool
        [void]$runner.AddScript({
            param($rootPath,$operationName,$requestArg)
            Set-StrictMode -Version 2
            $ErrorActionPreference = 'Stop'
            if (-not ('PcCleaner6Volumes.VolumeApi' -as [type])) {
                Add-Type -Path (Join-Path $rootPath 'PcCleaner.Native.dll')
            }
            . (Join-Path $rootPath 'GuiBackend.ps1')
            Invoke-PcGuiBackend $operationName $requestArg
        }.ToString(),$true).AddArgument($PSScriptRoot).AddArgument($Operation).AddArgument($Request)
        $handle = $runner.BeginInvoke()
        $script:PcGui.Jobs.Add([pscustomobject]@{
            Lane=$Lane; Runner=$runner; Handle=$handle; Completion=$Completion; Context=$Context; Cancelled=$false
        })
    } catch { $runner.Dispose(); throw }
    Update-PcGuiControls
}

function Stop-PcGuiWork([string[]]$Lanes) {
    foreach ($job in $script:PcGui.Jobs.ToArray()) {
        if ($job.Lane -in $Lanes -and !$job.Cancelled) {
            $job.Cancelled = $true
            if (!$job.Handle.IsCompleted) { try { [void]$job.Runner.BeginStop($null,$null) } catch {} }
        }
    }
}

function Test-PcGuiBusy([string[]]$Lanes) {
    foreach ($job in $script:PcGui.Jobs) {
        if (!$job.Cancelled -and $job.Lane -in $Lanes) { return $true }
    }
    return $false
}

function Receive-PcGuiWork {
    foreach ($job in $script:PcGui.Jobs.ToArray()) {
        if (!$job.Handle.IsCompleted -or !$script:PcGui.Jobs.Remove($job)) { continue }
        $items = @()
        $failure = ''
        try { $items = @($job.Runner.EndInvoke($job.Handle) | ForEach-Object { $_ }) }
        catch { $failure = $_.Exception.GetBaseException().Message }
        finally { $job.Runner.Dispose() }
        if ($job.Cancelled -or $script:PcGui.Closing) {
            if ($job.Lane -eq 'FileSearch' -and $job.Context -and $job.Context['ResultPath']) {
                Remove-PcGuiFullResult $job.Context['ResultPath']
            }
            continue
        }
        try { & $job.Completion $items $job.Context $failure }
        catch {
            $message = $_.Exception.GetBaseException().Message
            Set-PcGuiStatus $message
            if ($job.Lane -notin @('Folder','Sizes','Tree')) {
                Show-PcGuiMessage $message 'Операция прервана' Warning
            }
        }
    }
    Update-PcGuiControls
    Update-PcGuiSearchProgress
    Update-PcGuiDashboardProgress
    Update-PcGuiRecommendedProgress
    Update-PcGuiCopyProgress
}

function Get-PcGuiCart($Volume = $script:PcGui.Volume) {
    if (!$Volume -or !$Volume.CanClean) { return $null }
    $id = $Volume.VolumeId
    if (!$script:PcGui.Carts.ContainsKey($id)) {
        $script:PcGui.Carts[$id] = [Collections.Generic.Dictionary[string,object]]::new([StringComparer]::Ordinal)
    }
    return ,$script:PcGui.Carts[$id]
}

function Update-PcGuiControls {
    $c = $script:PcGui.Controls
    if (!$c) { return }
    $volume = $script:PcGui.Volume
    $folder = $script:PcGui.CurrentPath
    $planBusy = Test-PcGuiBusy @('KnownPlan','ManualPlan','RecommendedPlan','Transfer')
    $browseBusy = Test-PcGuiBusy @('Folder','Sizes')
    $dashboardBusy = Test-PcGuiBusy @('DiskOverview')
    $count = 0
    foreach ($mounted in $script:PcGui.Volumes) {
        if ($mounted.CanClean -and $script:PcGui.Carts.ContainsKey($mounted.VolumeId)) {
            $count += $script:PcGui.Carts[$mounted.VolumeId].Count
        }
    }
    $usable = $null -ne $volume -and $volume.CanClean -and !$planBusy
    $c.ScanButton.IsEnabled = $usable
    $c.PlanButton.IsEnabled = !$planBusy
    $c.PlanButton.Content = if ($count) { "План очистки · $count" } else { 'План очистки' }
    $eligibleSelection = $false
    if ($usable -and $null -ne $folder) {
        foreach ($row in $c.ContentsGrid.SelectedItems) {
            if ($row.Kind -eq 'File' -and $row.HasSize) { $eligibleSelection = $true; break }
        }
    }
    $c.AddButton.IsEnabled = $usable -and $eligibleSelection
    $c.UpButton.IsEnabled = ($null -ne $volume -and $folder -and $folder -ne $volume.Root)
    $c.RefreshButton.IsEnabled = $null -ne $folder
    $c.OpenButton.IsEnabled = $script:PcGui.FolderAvailable
    $c.QuarantineButton.IsEnabled = !$planBusy
    $c.SearchButton.IsEnabled = $null -ne $volume -and !$planBusy
    $c.CopyVerifyButton.IsEnabled = !$planBusy -and !$dashboardBusy
    $c.DashboardButton.IsEnabled = $script:PcGui.ActiveView -ne 'Dashboard'
    $c.ExplorerButton.IsEnabled = $null -ne $volume -and $script:PcGui.ActiveView -ne 'Explorer'
    $c.CancelScanButton.IsEnabled = $browseBusy -or $dashboardBusy -or (Test-PcGuiBusy @('KnownPlan','ManualPlan','RecommendedPlan'))
    $c.CancelScanButton.Visibility = if ($c.CancelScanButton.IsEnabled) { 'Visible' } else { 'Collapsed' }
    $c.BusyBar.IsIndeterminate = $browseBusy -or $planBusy -or $dashboardBusy -or (Test-PcGuiBusy @('Volumes'))
    $c.BusyBar.Visibility = if ($c.BusyBar.IsIndeterminate) { 'Visible' } else { 'Collapsed' }
    if ($script:PcGui.Vault) { Update-PcGuiVaultButtons }
    if ($script:PcGui.Search) { Update-PcGuiSearchControls }
    if ($script:PcGui.Dashboard) { Update-PcGuiDashboardControls }
    if ($script:PcGui.Quick) { Update-PcGuiRecommendedControls }
}

function Set-PcGuiTable($Report, [bool]$Measured) {
    $grid = $script:PcGui.Controls.ContentsGrid
    $remember = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    if ($Measured) { foreach ($row in $grid.SelectedItems) { [void]$remember.Add($row.Path) } }
    $newRows = @(foreach ($row in $Report.Rows) {
        $size = if (!$row.HasSize) { '—' } elseif ($row.IsPartial) { '≥ ' + (Format-PcGuiSize $row.Bytes) }
                else { Format-PcGuiSize $row.Bytes }
        $files = if (!$row.HasSize) { '—' } elseif ($row.IsPartial) { '≥ ' + $row.Files } else { [string]$row.Files }
        $state = switch ($row.Status) {
            'Protected'   { 'Ссылка / облачный путь' }
            'Unavailable' { 'Нет доступа' }
            'Partial'     { 'Частично' }
            'Limited'     { 'Частично' }
            'NotScanned'  { if ($Measured) { 'Лимит подсчёта' } else { 'Считаем…' } }
            default       { '' }
        }
        [pscustomobject]@{ Name=$row.Name; Path=$row.Path; Kind=$row.Kind; Bytes=$row.Bytes; Files=$row.Files
            HasSize=$row.HasSize; CanEnter=$row.CanEnter; SizeLabel=$size; FilesLabel=$files; State=$state
            KindLabel=$(if ($row.Kind -eq 'Directory') { 'Папка' } else { 'Файл' }) }
    })
    $grid.ItemsSource = $newRows
    if ($remember.Count) {
        foreach ($row in $newRows) { if ($remember.Contains($row.Path)) { [void]$grid.SelectedItems.Add($row) } }
    }
    if ($Measured) {
        $prefix = if ($Report.IsPartial) { '≥ ' } else { '' }
        $script:PcGui.Controls.SummaryText.Text = ('{0} объектов в папке · {1}{2} · {1}{3} файлов внутри' -f
            $Report.Rows.Count,$prefix,(Format-PcGuiSize $Report.Bytes),$Report.Files)
    } else {
        $script:PcGui.Controls.SummaryText.Text = ('{0} объектов в папке · подсчёт размеров' -f $Report.Rows.Count)
    }
}

function Set-PcGuiFolder([string]$Path) {
    $c = $script:PcGui.Controls
    $script:PcGui.CurrentPath = $Path
    $script:PcGui.FolderAvailable = $false
    Stop-PcGuiWork @('Folder','Sizes')
    $c.PathBox.Text = $Path
    $c.ContentsGrid.ItemsSource = @()
    $c.SummaryText.Text = 'Открываем папку…'
    Set-PcGuiStatus ('Читаем {0}' -f $Path)
    Start-PcGuiWork 'Folder' 'Folder' @{Path=$Path} {
        param($items,$target,$failure)
        if ($script:PcGui.CurrentPath -cne $target) { return }
        if ($failure -or !$items.Count) {
            $script:PcGui.Controls.SummaryText.Text = 'Папка недоступна'
            Set-PcGuiStatus $failure
            return
        }
        $script:PcGui.FolderAvailable = $true
        Set-PcGuiTable $items[0] $false
        Set-PcGuiStatus 'Считаем размеры подпапок. Их уже можно открывать.'
        Start-PcGuiWork 'Sizes' 'Sizes' @{Path=$target} {
            param($sizes,$folderPath,$sizeError)
            if ($script:PcGui.CurrentPath -cne $folderPath) { return }
            if ($sizeError -or !$sizes.Count) { Set-PcGuiStatus $sizeError; return }
            $report = $sizes[0]
            Set-PcGuiTable $report $true
            if ($report.IsPartial) { Set-PcGuiStatus 'Частичный подсчёт. Открой интересующую подпапку для уточнения.' }
            else { Set-PcGuiStatus 'Готово. Двойной щелчок открывает подпапку.' }
        } $target
    } $Path
}

function New-PcGuiTreeItem([string]$Path,[string]$Name) {
    $node = [Windows.Controls.TreeViewItem]::new()
    $node.Header = $Name
    $node.ToolTip = $Path
    $node.Tag = [pscustomobject]@{ Path=$Path; Loading=$false; Loaded=$false }
    $indicator = [Windows.Controls.TreeViewItem]::new()
    $indicator.Header = '…'
    $indicator.IsEnabled = $false
    [void]$node.Items.Add($indicator)
    return $node
}

function Set-PcGuiDrive($Drive,[string]$Target = '') {
    if (!$Drive) { return }
    Stop-PcGuiWork @('Folder','Sizes','Tree','KnownPlan')
    $script:PcGui.Volume = $Drive.Volume
    $c = $script:PcGui.Controls
    $c.FolderTree.Items.Clear()
    $root = New-PcGuiTreeItem $Drive.Volume.Root $Drive.Title
    [void]$c.FolderTree.Items.Add($root)
    $root.IsExpanded = $true
    if (!$Target) { $Target = $Drive.Volume.Root }
    Set-PcGuiFolder $Target
}

function Invoke-PcGuiAddress {
    $c = $script:PcGui.Controls
    $inputPath = $c.PathBox.Text.Trim().Trim('"')
    if ($inputPath -match '^[A-Z]:$') { $inputPath += '\' }
    if ($inputPath -notmatch '^[A-Z]:[\\/]' -or $inputPath.Substring(2).IndexOfAny([char[]]'*?"<>|:') -ge 0) {
        Set-PcGuiStatus 'Введи полный путь к локальной папке, например D:\Фото.'
        return
    }
    try { $path = [IO.Path]::GetFullPath($inputPath) } catch {
        Set-PcGuiStatus 'Не удалось прочитать путь.'
        return
    }
    if ($path -ne [IO.Path]::GetPathRoot($path)) { $path = $path.TrimEnd('\') }
    $drive = $c.DrivePicker.Items | Where-Object { $_.Volume.Root -eq [IO.Path]::GetPathRoot($path) } | Select-Object -First 1
    if (!$drive) { Set-PcGuiStatus 'Этот диск не найден среди доступных локальных томов.'; return }
    if ($drive -ne $c.DrivePicker.SelectedItem) {
        $script:PcGui.AddressDriveSwitch = $true
        try { $c.DrivePicker.SelectedItem = $drive } finally { $script:PcGui.AddressDriveSwitch = $false }
        Set-PcGuiDrive $drive $path
    } else { Set-PcGuiFolder $path }
}

function Add-PcGuiRowsToCart($Volume,[object[]]$Rows,[switch]$FromSearch) {
    $cart = Get-PcGuiCart $Volume
    if ($null -eq $cart) { return [pscustomobject]@{ Added=0; Count=0; Unavailable=$Rows.Count; Limit=0 } }
    $added = 0
    $unavailable = 0
    $overLimit = 0
    foreach ($row in $Rows) {
        if (!$row.Path -or [IO.Path]::GetPathRoot($row.Path) -ne $Volume.Root) { $unavailable++; continue }
        if ($FromSearch) {
            $eligible = $row.CanStage -and $null -ne $row.Guard
            $guard = $row.Guard
        } else {
            $eligible = $row.Kind -eq 'File' -and $row.HasSize
            $guard = $null
        }
        if (!$eligible) { $unavailable++; continue }
        if ($cart.ContainsKey($row.Path)) {
            if ($guard) { $cart[$row.Path] = $guard }
        } elseif ($cart.Count -lt 200) {
            $cart.Add($row.Path,$guard)
            $added++
        } else { $overLimit++ }
    }
    return [pscustomobject]@{ Added=$added; Count=$cart.Count; Unavailable=$unavailable; Limit=$overLimit }
}

function Add-PcGuiSelectedFiles {
    $selected = @($script:PcGui.Controls.ContentsGrid.SelectedItems | ForEach-Object { $_ })
    $result = Add-PcGuiRowsToCart $script:PcGui.Volume $selected
    Set-PcGuiStatus "Добавлено в план: $($result.Added). В плане $($result.Count) из 200."
    Update-PcGuiControls
}

function Format-PcGuiDiskMeasurement($Value) {
    if ($null -eq $Value.DiskDelta) { return 'Замер свободного места недоступен.' }
    $sign = if ($Value.DiskDelta -lt 0) { '−' } elseif ($Value.DiskDelta -gt 0) { '+' } else { '' }
    return ('Свободно по данным Windows: {0} → {1} ({2}{3}).' -f
        (Format-PcGuiSize $Value.FreeBefore),(Format-PcGuiSize $Value.FreeAfter),$sign,
        (Format-PcGuiSize ([Math]::Abs($Value.DiskDelta))))
}

function Show-PcGuiTransferResult($Value,[string]$Verb) {
    $summary = '{0} файлов: {1}  ·  {2}. Пропущено: {3}.' -f $Verb,$Value.Done,(Format-PcGuiSize $Value.Bytes),$Value.Skipped
    if ($Value.Missing) { $summary += "`nУже отсутствуют в партии: $($Value.Missing)." }
    $summary += "`n" + (Format-PcGuiDiskMeasurement $Value)
    if ($Verb -eq 'Перемещено в карантин' -and $Value.Done) {
        $summary += "`nКарантин занимает место на исходном диске до удаления партии."
    }
    if ($Value.JournalWarning) { $summary += "`nЖурнал сохранён целиком: " + $Value.JournalWarning }
    foreach ($issue in @($Value.Issues.ToArray() | Select-Object -First 5)) {
        $summary += "`n$($issue.Path) — $($issue.Problem)"
    }
    Show-PcGuiMessage $summary $Verb
}

function Invoke-PcGuiReview($Data,$Volume) {
    $plan = $Data.Plan
    if (!$plan.Files.Count) {
        $msg = 'Подходящих файлов не найдено.'
        if (@($plan.Sources | Where-Object State -eq 'Приложение запущено').Count) {
            $msg += "`nНекоторые кэши пропущены из-за запущенных приложений."
        }
        Show-PcGuiMessage $msg
        Set-PcGuiStatus 'План пуст.'
        return
    }
    $script:PcGui.ReviewOpen = $true
    try { $review = Show-PcGuiPlanReview -Owner $script:PcGui.Window -Plan $plan -Volume $Volume }
    finally { $script:PcGui.ReviewOpen = $false }
    if (!$review -or !$review.Files.Count) { Set-PcGuiStatus 'Предпросмотр закрыт.'; return }
    $approvedNames = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach ($entry in $review.Files) { [void]$approvedNames.Add($entry.Name) }
    $exact = @($plan.Files | Where-Object { $approvedNames.Contains($_.Name) })
    if ($exact.Count -ne $review.Files.Count) { throw 'Состав предпросмотра изменился. Построй план снова.' }
    $plan.Files = $exact
    $plan.Bytes = [long]($exact | Measure-Object Bytes -Sum).Sum
    Set-PcGuiStatus 'Проверяем отмеченные файлы и перемещаем их в карантин…'
    Start-PcGuiWork 'Transfer' 'Transfer' @{ Volume=$Volume; Plan=$plan; Rules=$Data.Rules } {
        param($items,$context,$failure)
        if ($failure) { throw $failure }
        $transfer = $items[0]
        Set-PcGuiStatus ('Перемещено в карантин: {0} · {1}' -f $transfer.Result.Done,$transfer.Location.Path)
        Show-PcGuiTransferResult $transfer.Result 'Перемещено в карантин'
        if ($transfer.Result.Done) { Update-PcGuiAfterDiskChanges @($transfer.Volume.Root) }
    }
}

function Invoke-PcGuiBatchedReview($Draft, [switch]$Recommended) {
    $batches = @($Draft.Batches | Where-Object { $_.Plan.Files.Count -gt 0 })
    $files = @(foreach ($batch in $batches) { $batch.Plan.Files })
    $skipped = @($Draft.Failures)
    if (!$Recommended) { $skipped += @(foreach ($batch in $Draft.Batches) { $batch.Plan.ManualSkipped }) }
    if (!$files.Count) {
        $msg = 'Подходящих файлов не найдено.'
        if ($skipped.Count) {
            $msg += "`n`n" + (($skipped | Select-Object -First 8 | ForEach-Object { "$($_.Path) — $($_.Problem)" }) -join "`n")
        }
        Show-PcGuiMessage $msg
        Set-PcGuiStatus 'План пуст.'
        return
    }
    $sources = if ($Recommended) { $Draft.Sources } else { @() }
    $display = [pscustomobject]@{
        Files=$files; Sources=$sources; ManualSkipped=$skipped; IsLimited=$false
        VolumeRoots=@($batches | ForEach-Object { $_.Volume.Root })
        ReviewTitle=if ($Recommended -and $Draft.PSObject.Properties['Mode'] -and $Draft.Mode -eq 'Deep') {
            'Что предлагает глубокая очистка'
        } else { 'Что предлагает быстрая очистка' }
    }
    $script:PcGui.ReviewOpen = $true
    try {
        $review = Show-PcGuiPlanReview -Owner $script:PcGui.Window -Plan $display -Volume $batches[0].Volume -InitiallyChecked -Recommended:$Recommended
    } finally { $script:PcGui.ReviewOpen = $false }
    if (!$review -or !$review.Files.Count) { Set-PcGuiStatus 'Предпросмотр закрыт.'; return }
    $approved = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach ($file in $review.Files) { [void]$approved.Add($file.Path) }
    if (@($files | Where-Object { $approved.Contains($_.Path) }).Count -ne $review.Files.Count) {
        throw 'Состав предпросмотра изменился. Построй план снова.'
    }

    $sent = @{}
    $requests = @(foreach ($batch in $batches) {
        $cart = Get-PcGuiCart $batch.Volume
        if ($cart -and !$Recommended) {
            foreach ($file in $batch.Plan.Files) {
                if (!$approved.Contains($file.Path)) { [void]$cart.Remove($file.Path) }
            }
        }
        $exact = @($batch.Plan.Files | Where-Object { $approved.Contains($_.Path) })
        if (!$exact.Count) { continue }
        $approvedPlan = $batch.Plan.PSObject.Copy()
        $approvedPlan.Files = $exact
        $approvedPlan.Bytes = [long]($exact | Measure-Object Bytes -Sum).Sum
        $sent[$batch.Volume.VolumeId] = $exact
        @{ Volume=$batch.Volume; Plan=$approvedPlan; Rules=$batch.Rules }
    })
    Set-PcGuiStatus 'Проверяем отмеченные файлы и перемещаем их в карантин на исходных дисках…'
    Start-PcGuiWork 'Transfer' 'TransferManual' @{ Batches=$requests } {
        param($items,$context,$failure)
        if ($failure) { throw $failure }
        $reviewed = $context.Reviewed
        $lines = [Collections.Generic.List[string]]::new()
        $changed = [Collections.Generic.List[string]]::new()
        $batchIds = [Collections.Generic.List[string]]::new()
        $moved = 0
        foreach ($batchResult in $items) {
            $disk = $batchResult.Volume.Root
            if ($batchResult.Failure) {
                $lines.Add(('{0} — {1}' -f $disk,$batchResult.Failure))
                continue
            }
            $result = $batchResult.Result
            $moved += $result.Done
            if ($result.Done) {
                $changed.Add($disk)
                if ($result.Batch) { $batchIds.Add($result.Batch) }
            }
            $cart = Get-PcGuiCart $batchResult.Volume
            if ($cart -and $reviewed.ContainsKey($batchResult.Volume.VolumeId)) {
                foreach ($file in $reviewed[$batchResult.Volume.VolumeId]) {
                    if ($result.MovedNames.Contains($file.Name)) { [void]$cart.Remove($file.Path) }
                }
            }
            $lines.Add(('{0} — {1} файлов, {2}. Пропущено: {3}.' -f $disk,$result.Done,(Format-PcGuiSize $result.Bytes),$result.Skipped))
            $lines.Add((Format-PcGuiDiskMeasurement $result))
            foreach ($issue in @($result.Issues.ToArray() | Select-Object -First 3)) {
                $lines.Add(('{0} — {1}' -f $issue.Path,$issue.Problem))
            }
        }
        Set-PcGuiStatus ('Перемещено в карантин: {0}.' -f $moved)
        Update-PcGuiAfterDiskChanges $changed.ToArray()
        if ($context.Recommended -and $moved) {
            $script:PcGui.Quick.BatchIds = $batchIds.ToArray()
            Set-PcGuiQuickStatus 'Файлы в карантине. Там их можно вернуть или удалить, чтобы освободить место.'
            Update-PcGuiRecommendedControls
        }
        if ($items.Count -eq 1 -and !$items[0].Failure) {
            Show-PcGuiTransferResult $items[0].Result 'Перемещено в карантин'
        } else {
            if ($moved) { $lines.Add('Карантин занимает место на исходных дисках до удаления партии.') }
            Show-PcGuiMessage (($lines.ToArray()) -join "`n") 'Результат переноса'
        }
    } @{ Reviewed=$sent; Recommended=[bool]$Recommended }
}

function Show-PcGuiEmptyPlan {
    $window = Import-PcGuiWindow 'EmptyPlanWindow.xaml'
    $window.Owner = $script:PcGui.Window
    if ($window.Owner.Icon) { $window.Icon = $window.Owner.Icon }
    $open = $window.FindName('PlanEmptyOpenFolders')
    $open.IsEnabled = $null -ne $script:PcGui.Volume
    $open.Add_Click({ $window.DialogResult = $true }.GetNewClosure())
    $script:PcGui.ReviewOpen = $true
    try { $openFolders = $window.ShowDialog() -eq $true }
    finally { $script:PcGui.ReviewOpen = $false }
    if ($openFolders) { Set-PcGuiExplorerView }
}

function Start-PcGuiManualPlan {
    $requests = @(foreach ($volume in $script:PcGui.Volumes) {
        if (!$volume.CanClean -or !$script:PcGui.Carts.ContainsKey($volume.VolumeId)) { continue }
        $cart = $script:PcGui.Carts[$volume.VolumeId]
        if (!$cart.Count) { continue }
        $paths = @($cart.Keys | ForEach-Object { $_ })
        $expected = [Collections.Generic.Dictionary[string,object]]::new([StringComparer]::Ordinal)
        foreach ($path in $paths) { if ($cart[$path]) { $expected.Add($path,$cart[$path]) } }
        @{ Volume=$volume; Paths=$paths; Expected=$expected }
    })
    if (!$requests.Count) { Show-PcGuiEmptyPlan; return }
    Set-PcGuiStatus 'Составляем точный план для выбранных файлов…'
    Start-PcGuiWork 'ManualPlan' 'ManualPlans' @{ Batches=$requests } {
        param($items,$context,$failure)
        if ($failure) { throw $failure }
        Invoke-PcGuiBatchedReview $items[0]
    }
}

function Start-PcGuiPlan([switch]$Manual) {
    if (Test-PcGuiBusy @('KnownPlan','ManualPlan','RecommendedPlan','Transfer')) { return }
    if ($Manual) { Start-PcGuiManualPlan; return }
    $volume = $script:PcGui.Volume
    if (!$volume -or !$volume.CanClean) { return }
    Set-PcGuiStatus ('Составляем точный план для {0}…' -f $volume.Root)
    Start-PcGuiWork 'KnownPlan' 'KnownPlan' @{ Volume=$volume } {
        param($items,$targetVolume,$failure)
        if ($failure) { throw $failure }
        if (!$script:PcGui.Volume -or $script:PcGui.Volume.VolumeId -ne $targetVolume.VolumeId) { return }
        Invoke-PcGuiReview $items[0] $targetVolume
    } $volume
}

function Update-PcGuiVaultButtons {
    $v = $script:PcGui.Vault
    $selected = $v.Grid.SelectedItem
    $busy = Test-PcGuiBusy @('VaultList','VaultAction','ImportVault')
    $v.Restore.IsEnabled = !$busy -and $selected -and $selected.Files -gt 0
    $v.Purge.IsEnabled = $v.Restore.IsEnabled
    $v.Open.IsEnabled = !$busy -and $null -ne $selected
    $v.Import.IsEnabled = !$busy
}

function Refresh-PcGuiVault {
    $v = $script:PcGui.Vault
    if (!$v) { return }
    Stop-PcGuiWork @('VaultList')
    $v.Status.Text = 'Проверяем карантин на подключённых дисках…'
    Start-PcGuiWork 'VaultList' 'Vault' @{} {
        param($items,$window,$failure)
        $v = $script:PcGui.Vault
        if (!$v -or $v.Window -ne $window) { return }
        if ($failure) { $v.Status.Text = $failure; return }
        $report = $items[0]
        $rows = @(foreach ($row in $report.Rows) {
            $row | Add-Member -NotePropertyName SizeLabel -NotePropertyValue (Format-PcGuiSize $row.Bytes) -PassThru |
                Add-Member -NotePropertyName DateLabel -NotePropertyValue ($row.Date.ToString('dd.MM.yyyy  HH:mm')) -PassThru
        })
        $v.Grid.ItemsSource = $rows
        if ($v.FocusIds.Count) {
            $recent = $rows | Where-Object { $_.Id -in $v.FocusIds } | Select-Object -First 1
            if ($recent) {
                $v.Grid.SelectedItem = $recent
                $v.Grid.ScrollIntoView($recent)
            }
            $v.FocusIds = @()
        }
        $v.Status.Text = if ($report.Rows.Count) { "Доступных партий: $($report.Rows.Count)." } else { 'Карантин пуст.' }
        if ($report.Warnings.Count) {
            $v.Status.Text += "`n" + (($report.Warnings | Select-Object -First 3) -join "`n")
        }
    } $v.Window
}

function Confirm-PcGuiPurge($Owner,$Batch) {
    $dialog = [Windows.Window]::new()
    $dialog.Owner = $Owner
    $dialog.Title = 'Окончательное удаление'
    $dialog.Width = 460
    $dialog.SizeToContent = 'Height'
    $dialog.WindowStartupLocation = 'CenterOwner'
    $dialog.ResizeMode = 'NoResize'
    $dialog.ShowInTaskbar = $false
    $dialog.FontFamily = 'Segoe UI'
    $dialog.FontSize = 14
    $panel = [Windows.Controls.StackPanel]::new()
    $panel.Margin = [Windows.Thickness]::new(24)
    $text = [Windows.Controls.TextBlock]::new()
    $text.TextWrapping = 'Wrap'
    $text.Text = "Партия на $($Batch.Drive) содержит $($Batch.Files) файлов ($(Format-PcGuiSize $Batch.Bytes)). После удаления восстановление невозможно.`n`nВведи УДАЛИТЬ для подтверждения."
    [void]$panel.Children.Add($text)
    $field = [Windows.Controls.TextBox]::new()
    $field.Margin = [Windows.Thickness]::new(0,12,0,12)
    $field.Padding = [Windows.Thickness]::new(6)
    [void]$panel.Children.Add($field)
    $buttons = [Windows.Controls.StackPanel]::new()
    $buttons.Orientation = 'Horizontal'
    $buttons.HorizontalAlignment = 'Right'
    $cancel = [Windows.Controls.Button]::new()
    $cancel.Content = 'Отмена'
    $cancel.IsCancel = $true
    $cancel.Padding = [Windows.Thickness]::new(12,6,12,6)
    [void]$buttons.Children.Add($cancel)
    $apply = [Windows.Controls.Button]::new()
    $apply.Content = 'Удалить навсегда'
    $apply.IsEnabled = $false
    $apply.Margin = [Windows.Thickness]::new(8,0,0,0)
    $apply.Padding = $cancel.Padding
    $field.Add_TextChanged({ $apply.IsEnabled = $field.Text.Trim() -eq 'УДАЛИТЬ' }.GetNewClosure())
    $apply.Add_Click({ if ($field.Text.Trim() -eq 'УДАЛИТЬ') { $dialog.DialogResult = $true } }.GetNewClosure())
    [void]$buttons.Children.Add($apply)
    [void]$panel.Children.Add($buttons)
    $dialog.Content = $panel
    $dialog.Add_Loaded({ [void]$field.Focus() }.GetNewClosure())
    return ($dialog.ShowDialog() -eq $true)
}

function Invoke-PcGuiVaultAction([string]$Action) {
    $v = $script:PcGui.Vault
    if (!$v -or !$v.Grid.SelectedItem -or (Test-PcGuiBusy @('VaultList','VaultAction','ImportVault'))) { return }
    $batch = $v.Grid.SelectedItem
    if ($Action -eq 'Purge') {
        if (!(Confirm-PcGuiPurge $v.Window $batch)) { return }
        $verb = 'Окончательно удалено'
    } else {
        $answer = [Windows.MessageBox]::Show($v.Window,('Вернуть файлы партии на {0} в исходные папки?' -f $batch.Drive),
            'Восстановление',[Windows.MessageBoxButton]::YesNoCancel,[Windows.MessageBoxImage]::Question,[Windows.MessageBoxResult]::No)
        if ($answer -ne [Windows.MessageBoxResult]::Yes) { return }
        $verb = 'Восстановлено'
    }
    $v.Status.Text = 'Выполняется операция…'
    Start-PcGuiWork 'VaultAction' 'VaultAction' @{ Batch=$batch; Action=$Action } {
        param($items,$context,$failure)
        if ($failure) { $script:PcGui.Vault.Status.Text = $failure; throw $failure }
        Show-PcGuiTransferResult $items[0] $context.Verb
        if ($items[0].Done) { Update-PcGuiAfterDiskChanges @($context.Root) }
        Refresh-PcGuiVault
    } @{ Verb=$verb; Root=$batch.Location.Root }
}

function Show-PcGuiQuarantine([string[]]$FocusIds = @()) {
    $dialog = Import-PcGuiWindow 'QuarantineWindow.xaml'
    $dialog.Owner = $script:PcGui.Window
    if ($dialog.Owner.Icon) { $dialog.Icon = $dialog.Owner.Icon }
    $script:PcGui.Vault = @{
        Window=$dialog; Grid=$dialog.FindName('VaultGrid'); Status=$dialog.FindName('VaultStatus')
        Restore=$dialog.FindName('RestoreVault'); Purge=$dialog.FindName('PurgeVault')
        Open=$dialog.FindName('OpenVault'); Import=$dialog.FindName('ImportVault'); FocusIds=@($FocusIds)
    }
    $v = $script:PcGui.Vault
    $v.Grid.Add_SelectionChanged({ Update-PcGuiVaultButtons })
    $v.Restore.Add_Click({ Invoke-PcGuiVaultAction 'Restore' })
    $v.Purge.Add_Click({ Invoke-PcGuiVaultAction 'Purge' })
    $v.Open.Add_Click({
        try { Open-PcGuiInExplorer $script:PcGui.Vault.Grid.SelectedItem.Path }
        catch { $script:PcGui.Vault.Status.Text = $_.Exception.GetBaseException().Message }
    })
    $v.Import.Add_Click({
        $picker = [Windows.Forms.FolderBrowserDialog]::new()
        try {
            $picker.Description = 'Выбери папку PC_Cleaner_Quarantine_v6 на исходном диске.'
            $picker.ShowNewFolderButton = $false
            if ($picker.ShowDialog() -eq [Windows.Forms.DialogResult]::OK) {
                $script:PcGui.Vault.Status.Text = 'Проверяем папку…'
                Start-PcGuiWork 'ImportVault' 'ImportVault' @{Path=$picker.SelectedPath} {
                    param($items,$context,$failure)
                    if ($failure) { $script:PcGui.Vault.Status.Text = $failure; return }
                    Refresh-PcGuiVault
                }
            }
        } finally { $picker.Dispose() }
    })
    $dialog.Add_Loaded({ Refresh-PcGuiVault })
    $dialog.Add_Closing({
        param($sender,$e)
        if (Test-PcGuiBusy @('VaultAction','ImportVault')) { $e.Cancel = $true }
    })
    try { [void]$dialog.ShowDialog() } finally {
        Stop-PcGuiWork @('VaultList')
        $script:PcGui.Vault = $null
    }
}

function Open-PcGuiInExplorer([string]$Path) {
    $directory = Resolve-PcExplorerDirectory $Path
    $clean = $directory.FullName
    if ($clean.EndsWith('\')) { $clean += '.' }
    Start-Process -FilePath (Join-Path ([Environment]::GetFolderPath('Windows')) 'explorer.exe') -ArgumentList ('"{0}"' -f $clean) -WindowStyle Normal
}

function Initialize-PcGuiEvents {
    $c = $script:PcGui.Controls
    $c.DrivePicker.Add_SelectionChanged({
        if (!$script:PcGui.AddressDriveSwitch -and $script:PcGui.ActiveView -eq 'Explorer') {
            Set-PcGuiDrive $script:PcGui.Controls.DrivePicker.SelectedItem
        }
    })
    $c.FolderTree.Add_SelectedItemChanged({
        param($sender,$eventData)
        if ($eventData.NewValue -and $eventData.NewValue.Tag) { Set-PcGuiFolder $eventData.NewValue.Tag.Path }
    })
    $c.FolderTree.AddHandler([Windows.Controls.TreeViewItem]::ExpandedEvent,[Windows.RoutedEventHandler]{
        param($sender,$eventData)
        $node = [Windows.Controls.TreeViewItem]$eventData.OriginalSource
        if (!$node.Tag -or $node.Tag.Loading -or $node.Tag.Loaded) { return }
        $node.Tag.Loading = $true
        Start-PcGuiWork 'Tree' 'Tree' @{Path=$node.Tag.Path} {
            param($items,$branch,$failure)
            $branch.Tag.Loading = $false
            $branch.Tag.Loaded = $true
            $branch.Items.Clear()
            if ($failure) { $branch.ToolTip = $failure; return }
            foreach ($entry in $items[0].Rows) {
                [void]$branch.Items.Add((New-PcGuiTreeItem $entry.Path $entry.Name))
            }
            if ($items[0].Limited) {
                $limit = [Windows.Controls.TreeViewItem]::new()
                $limit.Header = 'Часть папок скрыта лимитом'
                $limit.IsEnabled = $false
                [void]$branch.Items.Add($limit)
            }
        } $node
    })
    $c.ContentsGrid.Add_SelectionChanged({ Update-PcGuiControls })
    $c.ContentsGrid.Add_MouseDoubleClick({
        param($sender,$e)
        $row = $sender.SelectedItem
        if ($row -and $row.CanEnter) { Set-PcGuiFolder $row.Path }
    })
    $c.ContentsGrid.Add_KeyDown({
        param($sender,$e)
        $row = $sender.SelectedItem
        if ($e.Key -eq 'Enter' -and $row -and $row.CanEnter) { $e.Handled=$true; Set-PcGuiFolder $row.Path }
    })
    $c.RefreshButton.Add_Click({ if ($script:PcGui.CurrentPath) { Set-PcGuiFolder $script:PcGui.CurrentPath } })
    $c.UpButton.Add_Click({
        if ($script:PcGui.CurrentPath) {
            $parent = [IO.Directory]::GetParent($script:PcGui.CurrentPath)
            if ($parent) { Set-PcGuiFolder $parent.FullName }
        }
    })
    $c.OpenButton.Add_Click({
        try { Open-PcGuiInExplorer $script:PcGui.CurrentPath }
        catch { Set-PcGuiStatus $_.Exception.GetBaseException().Message }
    })
    $c.GoButton.Add_Click({ Invoke-PcGuiAddress })
    $c.PathBox.Add_KeyDown({ param($sender,$e) if ($e.Key -eq 'Enter') { $e.Handled=$true; Invoke-PcGuiAddress } })
    $c.AddButton.Add_Click({ Add-PcGuiSelectedFiles })
    $c.ScanButton.Add_Click({ Start-PcGuiPlan })
    $c.PlanButton.Add_Click({ Start-PcGuiPlan -Manual })
    $c.QuarantineButton.Add_Click({ Show-PcGuiQuarantine })
    $c.SearchButton.Add_Click({ Show-PcGuiSearch })
    $c.CopyVerifyButton.Add_Click({ Show-PcGuiCopyVerify })
    $c.CancelScanButton.Add_Click({
        Stop-PcGuiRecommended
        Stop-PcGuiWork @('Folder','Sizes','KnownPlan','ManualPlan','DiskOverview')
        $script:PcGui.Dashboard.Progress = $null
        $script:PcGui.Controls.SummaryText.Text = 'Подсчёт остановлен'
        Set-PcGuiStatus 'Сканирование остановлено.'
        Update-PcGuiControls
    })
    if ($c.HelpButton) {
        $c.HelpButton.Add_Click({
            Show-PcGuiMessage ("«Быстрая очистка» подбирает старые временные файлы, кэш DirectX и отчёты о сбоях. " +
                "«Глубокая очистка» дополнительно проверяет известные кэши программ на доступных дисках. " +
                "В обоих режимах проверь список, сними лишние отметки и подтверди перенос в карантин.`n`n" +
                "«Выбрать вручную» открывает папки. Выдели файлы через Ctrl или Shift, нажми «Выбранное в план», затем «План очистки». " +
                "Там же можно найти другие кэши. «Проверить диск» в обзоре показывает крупнейшие папки выбранного диска.`n`n" +
                "«Сверить копию» проверяет, какие файлы совпали после переноса с диска или папки.`n`n" +
                "«Проверять раз в неделю» запускает быструю проверку при открытом окне и показывает предложение. " +
                "В «Карантине» можно вернуть файлы или окончательно удалить партию, чтобы освободить место.") 'Как пользоваться'
        })
    }
}

try {
    Add-Type -AssemblyName PresentationFramework,PresentationCore,WindowsBase,System.Windows.Forms,System.Drawing
    if ([Threading.Thread]::CurrentThread.GetApartmentState() -ne 'STA') { throw 'Запусти PcCleaner.exe для открытия окна.' }
    if (-not ('PcCleaner6Volumes.VolumeApi' -as [type])) { Add-Type -Path (Join-Path $PSScriptRoot 'PcCleaner.Native.dll') }
    . (Join-Path $PSScriptRoot 'GuiBackend.ps1')
    . (Join-Path $PSScriptRoot 'ReviewGui.ps1')
    . (Join-Path $PSScriptRoot 'SearchGui.ps1')
    . (Join-Path $PSScriptRoot 'Maintenance.ps1')
    . (Join-Path $PSScriptRoot 'RecommendedGui.ps1')
    . (Join-Path $PSScriptRoot 'DashboardGui.ps1')
    . (Join-Path $PSScriptRoot 'CopyVerifyGui.ps1')
    $window = Import-PcGuiWindow 'MainWindow.xaml'
    $dashboardView = Import-PcGuiWindow 'Dashboard.xaml'
    $names = @('DrivePicker','FolderTree','RefreshButton','UpButton','OpenButton','ScanButton','AddButton','PlanButton','CopyVerifyButton',
        'QuarantineButton','SearchButton','PathBox','GoButton','ContentsGrid','StatusText','SummaryText','BusyBar','CancelScanButton',
        'DashboardHost','ExplorerPanel','DashboardButton','ExplorerButton')
    $controls = @{}
    foreach ($name in $names) {
        $controls[$name] = $window.FindName($name)
        if (!$controls[$name]) { throw ('В комплекте не найден элемент окна ' + $name) }
    }
    $controls.HelpButton = $window.FindName('HelpButton')
    if ($SelfCheck) {
        if (-not ('PcCleaner5.DuplicateIndex' -as [type])) { throw 'В комплекте отсутствует индекс полного поиска.' }
        if (-not ('PcCleaner5.CopyVerifyNative' -as [type])) { throw 'В комплекте отсутствует модуль сверки копий.' }
        foreach ($control in @('RecommendedCleanButton','DeepCleanButton','ManualCleanButton','MaintenanceToggle','MaintenanceReviewButton','RecommendedStatus','MaintenanceStatus','LastQuarantineButton')) {
            if (!$dashboardView.FindName($control)) { throw ('В комплекте не найден элемент окна ' + $control) }
        }
        $null = Import-PcGuiWindow 'ReviewWindow.xaml'
        $emptyPlan = Import-PcGuiWindow 'EmptyPlanWindow.xaml'
        if (!$emptyPlan.FindName('PlanEmptyOpenFolders') -or !$emptyPlan.FindName('PlanEmptyClose')) { throw 'Не найдены кнопки пустого плана.' }
        $null = Import-PcGuiWindow 'QuarantineWindow.xaml'
        $null = Import-PcGuiWindow 'SearchWindow.xaml'
        $copyWindow = Import-PcGuiWindow 'CopyVerifyWindow.xaml'
        foreach ($control in @('CopySourcePath','CopySourceBrowse','CopyDestinationPath','CopyDestinationBrowse','CopyStart','CopyStop',
            'CopyProgress','CopyStatus','CopySummary','CopyFilter','CopyResultsGrid','CopySelectedSource','CopySelectedDestination',
            'CopySelectedReason','CopyClose','CopyPreviousPage','CopyNextPage','CopyPageLabel','CopyPages')) {
            if (!$copyWindow.FindName($control)) { throw ('В окне сверки не найден элемент ' + $control) }
        }
        $volumeCount = @(Invoke-PcGuiBackend 'Volumes' @{}).Count
        Write-Output "PC Cleaner 6.8 GUI: OK ($volumeCount local volumes)"
        return
    }
    $script:PcGui = @{
        Window=$window; Controls=$controls; Jobs=[Collections.Generic.List[object]]::new()
        Pool=[RunspaceFactory]::CreateRunspacePool(1,3); Carts=@{}; AddressDriveSwitch=$false
        Volumes=@(); Volume=$null; CurrentPath=$null; FolderAvailable=$false; Vault=$null; Search=$null; Closing=$false
        ActiveView='Dashboard'; Dashboard=$null; Quick=$null; ReviewOpen=$false; CopyVerify=$null
    }
    $script:PcGui.Pool.Open()
    $desktopIcon = $null
    try {
        $desktopIcon = [Drawing.Icon]::ExtractAssociatedIcon((Join-Path $PSScriptRoot 'PcCleaner.exe'))
        $window.Icon = [Windows.Interop.Imaging]::CreateBitmapSourceFromHIcon($desktopIcon.Handle,[Windows.Int32Rect]::Empty,
            [Windows.Media.Imaging.BitmapSizeOptions]::FromEmptyOptions())
    } catch {} finally { if ($desktopIcon) { $desktopIcon.Dispose() } }
    Initialize-PcGuiEvents
    Initialize-PcGuiDashboard $dashboardView
    Update-PcGuiControls
    $timer = [Windows.Threading.DispatcherTimer]::new()
    $timer.Interval = [TimeSpan]::FromMilliseconds(70)
    $timer.Add_Tick({ Receive-PcGuiWork })
    $maintenanceTimer = [Windows.Threading.DispatcherTimer]::new([Windows.Threading.DispatcherPriority]::Background)
    $maintenanceTimer.Interval = [TimeSpan]::FromSeconds(30)
    $maintenanceTimer.Add_Tick({ Invoke-PcGuiMaintenanceIfDue })
    $window.Add_Loaded({
        Set-PcGuiStatus 'Определяем доступные диски…'
        Start-PcGuiWork 'Volumes' 'Volumes' @{} {
            param($volumes,$context,$failure)
            if ($failure) { Set-PcGuiStatus $failure; return }
            Set-PcGuiVolumeSnapshot $volumes
            if (!$volumes.Count) { Set-PcGuiStatus 'Доступные локальные диски не найдены.'; return }
            Set-PcGuiStatus 'Выбери диск для анализа.'
            Invoke-PcGuiMaintenanceIfDue
        }
    })
    $window.Add_Closing({
        param($sender,$e)
        if (Test-PcGuiBusy @('Transfer','VaultAction','ImportVault')) { $e.Cancel = $true; return }
        $script:PcGui.Closing = $true
    })
    $timer.Start()
    $maintenanceTimer.Start()
    try { [void]$window.ShowDialog() }
    finally {
        $timer.Stop()
        $maintenanceTimer.Stop()
        Stop-PcGuiWork @('Volumes','Tree','Folder','Sizes','KnownPlan','ManualPlan','VaultList','FileSearch','FileSearchPage',
            'DiskOverview','DashboardVolumes','RecommendedPlan','CopyVerify')
        foreach ($job in $script:PcGui.Jobs.ToArray()) {
            $job.Runner.Dispose()
            if ($job.Lane -eq 'FileSearch' -and $job.Context -and $job.Context['ResultPath']) {
                Remove-PcGuiFullResult $job.Context['ResultPath']
            }
        }
        $script:PcGui.Pool.Dispose()
    }
} catch {
    $message = $_.Exception.GetBaseException().Message
    if ($SelfCheck) { throw }
    Add-Type -AssemblyName System.Windows.Forms -ErrorAction SilentlyContinue
    [void][Windows.Forms.MessageBox]::Show($message,'PC Cleaner — ошибка',[Windows.Forms.MessageBoxButtons]::OK,
        [Windows.Forms.MessageBoxIcon]::Error)
    exit 1
}
