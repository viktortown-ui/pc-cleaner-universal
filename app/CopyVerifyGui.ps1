function Format-PcGuiCopyCounts($Counts) {
    'Совпали {0:N0}  ·  Пропали {1:N0}  ·  Отличаются {2:N0}  ·  Только в новой копии {3:N0}  ·  Не проверены {4:N0}' -f
        $Counts['Identical'],$Counts['Missing'],$Counts['Changed'],$Counts['Extra'],$Counts['Unverified']
}

function Update-PcGuiCopyControls($View) {
    $View.Start.IsEnabled = !$View.Busy -and $View.Source.Text.Trim() -and $View.Destination.Text.Trim()
    $View.Stop.IsEnabled = $View.Busy -and !$View.StopRequested
    $View.Source.IsEnabled = !$View.Busy
    $View.Destination.IsEnabled = !$View.Busy
    $View.SourceBrowse.IsEnabled = !$View.Busy
    $View.DestinationBrowse.IsEnabled = !$View.Busy
    $View.Filter.IsEnabled = $null -ne $View.Report -and !$View.Busy
    $View.PageBar.Visibility = if ($null -ne $View.Report -and !$View.Busy) { 'Visible' } else { 'Collapsed' }
    $View.Progress.Visibility = if ($View.Busy) { 'Visible' } else { 'Collapsed' }
    $View.Progress.IsIndeterminate = $View.Busy
    $View.Previous.IsEnabled = !$View.Busy -and $View.Page -gt 1
    $View.Next.IsEnabled = !$View.Busy -and $View.Page -lt $View.Pages
}

function Reset-PcGuiCopyResult($View) {
    $View.Report = $null
    $View.Grid.ItemsSource = $null
    $View.Summary.Text = ''
    $View.PageLabel.Text = ''
    $View.Page = 0
    $View.Pages = 0
    $View.Filter.SelectedIndex = 0
}

function Show-PcGuiCopyPage($View, [long]$Number = 1) {
    if (!$View.Report -or $View.Busy -or !$View.Filter.SelectedItem) { return }
    $data = Read-PcGuiCopyVerifyPage $View.Report $View.Filter.SelectedItem.Tag $Number
    $labels = @{
        Identical='Совпал'; Missing='Пропал'; Changed='Отличается'; Extra='Только в новой копии'; Unverified='Не проверен'
    }
    $descriptions = @{
        Identical='Содержимое совпало.'; Missing='По этому пути в копии файла нет.'; Extra='По этому пути в исходной папке файла нет.'
    }
    $View.Grid.ItemsSource = @(foreach ($row in $data.Rows) {
        [pscustomobject]@{
            State = $row.State
            StateLabel = $labels[$row.State]
            RelativePath = $row.RelativePath
            SourceSize = if ($row.SourceBytes -ge 0) { Format-PcGuiSize $row.SourceBytes } else { '—' }
            DestinationSize = if ($row.DestinationBytes -ge 0) { Format-PcGuiSize $row.DestinationBytes } else { '—' }
            Reason = if ($row.Problem) { $row.Problem } else { $descriptions[$row.State] }
            SourcePath = $row.SourcePath
            DestinationPath = $row.DestinationPath
        }
    })
    $View.Page = $data.Page
    $View.Pages = $data.TotalPages
    $View.PageLabel.Text = if ($data.TotalRows) { 'Страница {0:N0} из {1:N0} · записей {2:N0}' -f $data.Page,$data.TotalPages,$data.TotalRows }
        else { 'Нет записей в этой категории' }
    if ($View.Grid.Items.Count) { $View.Grid.SelectedIndex = 0 }
    Update-PcGuiCopyControls $View
}

function Select-PcGuiCopyFolder($Box, [string]$Description) {
    $picker = [Windows.Forms.FolderBrowserDialog]::new()
    try {
        $picker.Description = $Description
        $picker.ShowNewFolderButton = $false
        $picker.RootFolder = [Environment+SpecialFolder]::MyComputer
        $current = $Box.Text.Trim().Trim('"')
        if ($current -and [IO.Directory]::Exists($current)) { $picker.SelectedPath = $current }
        if ($picker.ShowDialog() -eq [Windows.Forms.DialogResult]::OK) { $Box.Text = $picker.SelectedPath }
    } finally { $picker.Dispose() }
}

function Stop-PcGuiCopyVerify($View) {
    if (!$View.Busy -or $View.StopRequested) { return }
    $View.StopRequested = $true
    $View.Status.Text = 'Останавливаем сверку…'
    $View.CancelSource.Cancel()
    Update-PcGuiCopyControls $View
}

function Start-PcGuiCopyVerify($View) {
    if (!$View.Start.IsEnabled) { return }
    Reset-PcGuiCopyResult $View
    $source = $View.Source.Text.Trim().Trim('"')
    $destination = $View.Destination.Text.Trim().Trim('"')
    if ($source -match '^[a-zA-Z]:$') { $source += '\' }
    if ($destination -match '^[a-zA-Z]:$') { $destination += '\' }
    $View.CancelSource = [Threading.CancellationTokenSource]::new()
    $View.ProgressData = [hashtable]::Synchronized(@{ Latest=$null })
    $View.LastSample = $null
    $View.Busy = $true
    $View.StopRequested = $false
    $View.Status.Text = 'Подготавливаем сверку…'
    $View.Status.ToolTip = $null
    Update-PcGuiCopyControls $View
    try {
        Start-PcGuiWork 'CopyVerify' 'CopyVerify' @{
            SourcePath=$source; DestinationPath=$destination; Cancellation=$View.CancelSource.Token; Progress=$View.ProgressData
        } {
            param($items,$view,$failure)
            $view.Busy = $false
            $view.CancelSource.Dispose()
            $view.CancelSource = $null
            $view.ProgressData = $null
            $view.LastSample = $null
            $view.Status.ToolTip = $null
            if ($view.ClosePending) { $view.Window.Close(); return }
            if ($failure -or !$items.Count) {
                $view.Status.Text = if ($view.StopRequested) { 'Сверка остановлена.' }
                    elseif ($failure) { 'Сверка не выполнена. ' + $failure }
                    else { 'Сверка не вернула результат.' }
            } else {
                $view.Report = $items[0]
                $counts = $view.Report.Counts
                $view.Summary.Text = Format-PcGuiCopyCounts $counts
                $view.Status.Text = if ($view.Report.Cancelled) { 'Сверка остановлена. Показаны записи, проверенные до остановки.' }
                    elseif ($view.Report.IsPartial) { 'Сверка завершена с пропусками. Подробности в категории «Не проверены».' }
                    elseif ($counts['Missing'] -or $counts['Changed'] -or $counts['Extra']) {
                        'Сверка завершена. В копии есть различия.'
                    } elseif ($counts['Identical']) { 'Сверка завершена. Все файлы совпали.' }
                    else { 'Сверка завершена. В выбранных папках файлов нет.' }
                Show-PcGuiCopyPage $view
            }
            Update-PcGuiCopyControls $view
        } $View
    } catch {
        $View.Status.Text = 'Не удалось начать сверку. ' + $_.Exception.GetBaseException().Message
        $View.CancelSource.Dispose()
        $View.CancelSource = $null
        $View.Busy = $false
        $View.ProgressData = $null
        Update-PcGuiCopyControls $View
    }
}

function Update-PcGuiCopyProgress {
    $view = $script:PcGui.CopyVerify
    if (!$view -or !$view.Busy -or $view.StopRequested) { return }
    $sample = $view.ProgressData['Latest']
    if (!$sample -or [Object]::ReferenceEquals($sample,$view.LastSample)) { return }
    $view.LastSample = $sample
    $view.Summary.Text = Format-PcGuiCopyCounts $sample.Counts
    $view.Status.Text = 'Сверяем · записей {0:N0} · прочитано {1}' -f $sample.Checked,(Format-PcGuiSize $sample.BytesRead)
    $path = [string]$sample.CurrentPath
    if ($path.Length -gt 160) { $path = '…' + $path.Substring($path.Length - 159) }
    if ($path) { $view.Status.Text += ' · ' + $path }
    $view.Status.ToolTip = $sample.CurrentPath
}

function Show-PcGuiCopyVerify {
    if ($script:PcGui.CopyVerify) { return }
    $window = Import-PcGuiWindow 'CopyVerifyWindow.xaml'
    $window.Owner = $script:PcGui.Window
    if ($window.Owner.Icon) { $window.Icon = $window.Owner.Icon }
    $view = @{
        Window=$window; Busy=$false; StopRequested=$false; ClosePending=$false; Report=$null
        Page=0; Pages=0; CancelSource=$null; ProgressData=$null; LastSample=$null
        Source=$window.FindName('CopySourcePath'); SourceBrowse=$window.FindName('CopySourceBrowse')
        Destination=$window.FindName('CopyDestinationPath'); DestinationBrowse=$window.FindName('CopyDestinationBrowse')
        Start=$window.FindName('CopyStart'); Stop=$window.FindName('CopyStop'); Progress=$window.FindName('CopyProgress')
        Status=$window.FindName('CopyStatus'); Summary=$window.FindName('CopySummary'); Filter=$window.FindName('CopyFilter')
        Grid=$window.FindName('CopyResultsGrid'); Close=$window.FindName('CopyClose')
        Previous=$window.FindName('CopyPreviousPage'); Next=$window.FindName('CopyNextPage'); PageLabel=$window.FindName('CopyPageLabel')
        PageBar=$window.FindName('CopyPages')
    }
    $script:PcGui.CopyVerify = $view
    foreach ($entry in @(
        @('All','Все результаты'),@('Identical','Совпали'),@('Missing','Пропали'),@('Changed','Отличаются'),
        @('Extra','Только в новой копии'),@('Unverified','Не проверены')
    )) {
        $item = [Windows.Controls.ComboBoxItem]::new()
        $item.Content = $entry[1]
        $item.Tag = $entry[0]
        [void]$view.Filter.Items.Add($item)
    }
    $view.Filter.SelectedIndex = 0
    $view.Filter.Add_SelectionChanged({ Show-PcGuiCopyPage $script:PcGui.CopyVerify })
    $locationsChanged = {
        $view = $script:PcGui.CopyVerify
        if ($view.Busy) { return }
        Reset-PcGuiCopyResult $view
        $view.Status.Text = 'Выбери исходную папку и папку с копией.'
        Update-PcGuiCopyControls $view
    }
    $view.Source.Add_TextChanged($locationsChanged)
    $view.Destination.Add_TextChanged($locationsChanged)
    $view.SourceBrowse.Add_Click({ Select-PcGuiCopyFolder $script:PcGui.CopyVerify.Source 'Выбери исходный диск или папку' })
    $view.DestinationBrowse.Add_Click({ Select-PcGuiCopyFolder $script:PcGui.CopyVerify.Destination 'Выбери диск или папку с копией' })
    $view.Start.Add_Click({ Start-PcGuiCopyVerify $script:PcGui.CopyVerify })
    $view.Stop.Add_Click({ Stop-PcGuiCopyVerify $script:PcGui.CopyVerify })
    $view.Previous.Add_Click({ $view = $script:PcGui.CopyVerify; Show-PcGuiCopyPage $view ($view.Page - 1) })
    $view.Next.Add_Click({ $view = $script:PcGui.CopyVerify; Show-PcGuiCopyPage $view ($view.Page + 1) })
    $view.Close.Add_Click({ $script:PcGui.CopyVerify.Window.Close() })
    $window.Add_Closing({
        param($sender,$e)
        $view = $script:PcGui.CopyVerify
        if (!$view.Busy) { return }
        $e.Cancel = $true
        $view.ClosePending = $true
        Stop-PcGuiCopyVerify $view
    })
    Update-PcGuiCopyControls $view
    try { [void]$window.ShowDialog() }
    finally {
        if ($view.CancelSource) { $view.CancelSource.Cancel() }
        $script:PcGui.CopyVerify = $null
    }
}
