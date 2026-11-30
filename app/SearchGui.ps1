function Get-PcGuiSearchPath($Search) {
    if ($Search.Scope.SelectedIndex -eq 1) { return $Search.Folder }
    if ($Search.Scope.SelectedIndex -in 2,3 -and $Search.Roots.Count -eq 2) { return $Search.Roots[0].Root }
    return $Search.Volume.Root
}

function Get-PcGuiSearchRoots {
    $volumes = $script:PcGui.Volumes
    $pair = @(foreach ($letter in @('C', 'D')) {
        $volume = $volumes | Where-Object {
            $_.Letter -eq $letter -and $_.Root -eq ($letter + ':\') -and $_.CanClean -and $_.VolumeId
        } | Select-Object -First 1
        if ($volume) { $volume }
    })
    if ($pair.Count -eq 2 -and $pair[0].VolumeId -ne $pair[1].VolumeId) { $pair }
}

function Get-PcGuiSearchRowVolume($Search, $Row) {
    $actual = $Row.Volume
    if (!$Row.CanStage -or $null -eq $Row.Guard -or !$actual -or !$actual.CanClean -or !$actual.VolumeId) { return }
    try {
        $pathRoot = [IO.Path]::GetPathRoot($Row.Path)
        if ($pathRoot -ne $actual.Root) { return }
    } catch {
        return
    }
    $expected = if ($Search.Scope.SelectedIndex -in 2,3) { $Search.Roots } else { $Search.Volume }
    foreach ($volume in $expected) {
        if ($volume.CanClean -and $volume.VolumeId -eq $actual.VolumeId -and $volume.Root -eq $actual.Root) { return $volume }
    }
}

function Update-PcGuiSearchControls {
    $search = $script:PcGui.Search
    if (!$search) { return }
    $running = $null -ne $search.CancelSource
    $busy = $running -or $search.PageLoading
    $duplicates = $search.Type.SelectedIndex -ge 1
    $combined = $search.Scope.SelectedIndex -in 2,3
    $supported = if ($combined) { $duplicates -and $search.Roots.Count -eq 2 }
                 else { !$duplicates -or $search.Volume.CanClean }
    $search.Start.IsEnabled = !$busy -and $supported
    $search.Stop.IsEnabled = $running -and !$search.StopRequested
    $search.Type.IsEnabled = !$busy
    $search.Scope.IsEnabled = !$busy
    $search.Progress.Visibility = if ($busy) { 'Visible' } else { 'Hidden' }
    if (!$running -or $search.StopRequested) { $search.Progress.IsIndeterminate = $busy }
    $hasPages = $search.ResultPath -and $search.TotalPages -gt 0
    $search.PageBar.Visibility = if ($hasPages) { 'Visible' } else { 'Collapsed' }
    $search.PageText.Text = if ($hasPages) { 'Страница {0:N0} из {1:N0}' -f $search.Page,$search.TotalPages } else { '' }
    $search.PrevPage.IsEnabled = !$busy -and $hasPages -and $search.Page -gt 1
    $search.NextPage.IsEnabled = !$busy -and $hasPages -and $search.Page -lt $search.TotalPages
    $search.Copy.IsEnabled = $null -ne $search.Grid.SelectedItem
    $canAdd = $false
    if (!$busy) {
        foreach ($row in $search.Grid.SelectedItems) {
            if (Get-PcGuiSearchRowVolume $search $row) { $canAdd = $true; break }
        }
    }
    $search.Add.IsEnabled = $canAdd
}

function Clear-PcGuiSearchResult($Search) {
    if ($Search.ResultPath) { $null = Remove-PcGuiFullResult $Search.ResultPath }
    $Search.ResultPath = ''
    $Search.Page = 0
    $Search.TotalPages = 0
    $Search.ResultNote = ''
    $Search.IsPartial = $false
    $Search.Checked = 0
    $Search.Grid.ItemsSource = @()
    $Search.Summary.Text = ''
    $Search.Location.Text = ''
}

function Reset-PcGuiSearchView {
    $search = $script:PcGui.Search
    if (!$search -or $search.CancelSource -or $search.PageLoading) { return }
    $duplicates = $search.Type.SelectedIndex -ge 1
    $crossAvailable = $duplicates -and $search.Roots.Count -eq 2
    $search.Scope.Items[2].IsEnabled = $crossAvailable
    $search.Scope.Items[3].IsEnabled = $crossAvailable
    if (!$crossAvailable -and $search.Scope.SelectedIndex -in 2,3) { $search.Scope.SelectedIndex = 0 }
    $combined = $search.Scope.SelectedIndex -in 2,3
    $full = $search.Scope.SelectedIndex -eq 3
    $path = Get-PcGuiSearchPath $search
    $search.Hint.Text = if ($full) {
        'Диски C: и D: · без лимитов времени, количества и размера. Поиск можно остановить.'
    } elseif ($combined) { 'Диски C: и D: · одна группа может содержать копии с обоих дисков.' } else { $path }
    $search.Hint.ToolTip = $search.Hint.Text
    Clear-PcGuiSearchResult $search
    foreach ($column in $search.Grid.Columns) {
        if ($column.SortMemberPath -eq 'GroupLabel' -or $column.Header -eq 'Группа') {
            $column.Visibility = if ($duplicates) { 'Visible' } else { 'Collapsed' }
        }
    }
    $search.Status.Text = if ($full) {
        'Сравнивается содержимое, включая пустые файлы. Результаты будут разбиты на страницы.'
    } elseif (!$duplicates) {
        'Будут показаны до 500 самых больших найденных файлов.'
    } elseif (($combined -or $search.Volume.CanClean) -and $search.Type.SelectedIndex -eq 2) {
        'Сравнивается содержимое всех непустых файлов в пределах лимитов поиска.'
    } elseif ($combined -or $search.Volume.CanClean) {
        'У файлов от 1 МБ сравнивается содержимое. Отмечать файлы можно после поиска.'
    } else {
        'Точный поиск дубликатов доступен на локальных несъёмных дисках NTFS.'
    }
    Update-PcGuiSearchControls
}

function Update-PcGuiSearchProgress {
    $search = $script:PcGui.Search
    if (!$search -or !$search.CancelSource -or $search.StopRequested) { return }
    $sample = $search.ProgressData['Latest']
    if (!$sample) { return }
    $phase = if ($sample.PSObject.Properties['Phase']) { [string]$sample.Phase } else { 'Scan' }
    if (!$search.FullActive) {
        $search.Status.Text = if ($phase -eq 'Hash') {
            'Сравниваем содержимое · проверено файлов {0:N0}' -f $sample.FilesChecked
        } else { 'Обходим папки · проверено объектов {0:N0}' -f $sample.Checked }
        return
    }
    $hashTotal = if ($sample.PSObject.Properties['HashCandidates']) { [long]$sample.HashCandidates }
                 elseif ($sample.PSObject.Properties['Candidates']) { [long]$sample.Candidates }
                 else { 0 }
    $processed = if ($sample.PSObject.Properties['Processed']) { [long]$sample.Processed }
                 elseif ($sample.PSObject.Properties['FilesChecked']) { [long]$sample.FilesChecked }
                 else { 0 }
    $search.Status.Text = switch ($phase) {
        'Index' { 'Готовим индекс · просмотрено объектов {0:N0}' -f $sample.Checked }
        'Hash' {
            $text = 'Сравниваем содержимое · проверено файлов {0:N0}' -f $sample.FilesChecked
            if ($hashTotal -gt 0) {
                $text += ' · кандидатов обработано {0:N0} из {1:N0}' -f $processed,$hashTotal
            }
            if ($sample.PSObject.Properties['HashBytes'] -and $sample.HashBytes) {
                $text += ' · прочитано ' + (Format-PcGuiSize $sample.HashBytes)
            }
            $text
        }
        'Results' { 'Подготавливаем страницы результатов…' }
        default { 'Обходим C: и D: · просмотрено объектов {0:N0}' -f $sample.Checked }
    }
    if ($sample.PSObject.Properties['Skipped'] -and $sample.Skipped) {
        $search.Status.Text += ' · пропущено {0:N0}' -f $sample.Skipped
    }
    $search.Progress.IsIndeterminate = $phase -ne 'Hash' -or $hashTotal -le 0
    if (!$search.Progress.IsIndeterminate) {
        $search.Progress.Value = [Math]::Min(100, [Math]::Max(0, (100.0 * $processed / $hashTotal)))
    }
    $search.Location.Text = if ($sample.PSObject.Properties['CurrentPath']) { [string]$sample.CurrentPath } else { '' }
    if ($search.Location.Text -and $sample.PSObject.Properties['CurrentFileBytes'] -and
        $sample.PSObject.Properties['CurrentFileSize'] -and $sample.CurrentFileSize -gt 0) {
        $search.Location.Text = '[{0} из {1}] {2}' -f (Format-PcGuiSize $sample.CurrentFileBytes),(Format-PcGuiSize $sample.CurrentFileSize),$search.Location.Text
    }
}

function Stop-PcGuiFileSearch {
    $search = $script:PcGui.Search
    if (!$search -or !$search.CancelSource) { return }
    $source = $search.CancelSource
    if ($search.FullActive) {
        if (!$search.StopRequested) {
            $search.StopRequested = $true
            $source.Cancel()
            $search.Status.Text = 'Останавливаем поиск…'
            Update-PcGuiSearchControls
        }
        return
    }
    $search.CancelSource = $null
    $source.Cancel()
    Stop-PcGuiWork @('FileSearch')
    $source.Dispose()
    $search.Location.Text = ''
    $search.Status.Text = 'Поиск остановлен.'
    Update-PcGuiSearchControls
}

function Set-PcGuiSearchResult($Search, $Report, $Context) {
    if ($Context.Full) {
        $Search.ResultPath = [string]$Report.FullResultPath
        $Search.Page = [long]$Report.Page
        $Search.TotalPages = [long]$Report.TotalPages
    }
    if ($Report.PSObject.Properties['Note']) { $Search.ResultNote = [string]$Report.Note }
    if ($Report.PSObject.Properties['IsPartial']) { $Search.IsPartial = [bool]$Report.IsPartial }
    if ($Report.PSObject.Properties['Checked']) { $Search.Checked = [long]$Report.Checked }
    $rows = @(foreach ($file in $Report.Rows) {
        [pscustomobject]@{
            Path=$file.Path; Name=$file.Name; GroupLabel=$file.GroupLabel; Bytes=$file.Bytes; Guard=$file.Guard
            SizeLabel=(Format-PcGuiSize $file.Bytes); CanStage=$file.CanStage; ModifiedUtc=$file.ModifiedUtc
            Volume=$(if ($file.PSObject.Properties['Volume']) { $file.Volume })
            Drive=$(if ($file.PSObject.Properties['Drive']) { $file.Drive })
            ModifiedLabel=$(if ($file.ModifiedUtc) { ([datetime]$file.ModifiedUtc).ToLocalTime().ToString('dd.MM.yyyy HH:mm') })
        }
    })
    $Search.Grid.ItemsSource = $rows
    $Search.Grid.SelectedIndex = -1
    $Search.Summary.Text = if ($Context.Mode -eq 'Duplicates') {
        $summary = 'Групп {0:N0} · файлов {1:N0}' -f $Report.Groups,$Report.Matches
        if ($Context.Combined -and $Report.PSObject.Properties['CrossGroups']) {
            $summary += ' · между дисками {0:N0}' -f $Report.CrossGroups
        }
        $summary
    } else { 'В списке {0:N0} · проверено {1:N0}' -f $rows.Count,$Search.Checked }
    $Search.Status.Text = if ($Search.IsPartial) {
        if ($Search.ResultNote) { 'Частичный результат · ' + $Search.ResultNote }
        else { 'Частичный результат. Часть файлов не удалось проверить.' }
    } elseif (!$rows.Count) { 'Подходящих файлов не найдено.' }
    else { 'Выдели нужные строки и добавь их в план. Для нескольких удерживай Ctrl.' }
}

function Start-PcGuiFileSearch {
    $search = $script:PcGui.Search
    if (!$search -or $search.CancelSource -or $search.PageLoading -or !$search.Start.IsEnabled) { return }
    $resultPath = ''
    try {
        Clear-PcGuiSearchResult $search
        $search.Status.Text = 'Начинаем обход…'
        $search.Progress.IsIndeterminate = $true
        $search.ProgressData = [hashtable]::Synchronized(@{ Latest=$null })
        $search.CancelSource = [Threading.CancellationTokenSource]::new()
        $search.StopRequested = $false
        $mode = if ($search.Type.SelectedIndex -ge 1) { 'Duplicates' } else { 'Largest' }
        $combined = $search.Scope.SelectedIndex -in 2,3
        $full = $search.Scope.SelectedIndex -eq 3
        $search.FullActive = $full
        $initialVolume = if ($combined) { $search.Roots[0] } else { $search.Volume }
        $request = @{
            Volume=$initialVolume; Path=(Get-PcGuiSearchPath $search); Mode=$mode
            Progress=$search.ProgressData; Cancellation=$search.CancelSource.Token
        }
        if ($combined) { $request.Roots = @($search.Roots) }
        if ($full) {
            $resultPath = Get-PcGuiNewFullResultPath
            $request.Full = $true
            $request.ResultPath = $resultPath
        } else {
            $request.MinBytes = if ($search.Type.SelectedIndex -eq 2) { 1 } else { 1MB }
        }
        Start-PcGuiWork 'FileSearch' 'FileSearch' $request {
            param($items,$context,$failure)
            $view = $script:PcGui.Search
            if (!$view -or $view.Window -ne $context.Window) {
                if ($context.ResultPath) { $null = Remove-PcGuiFullResult $context.ResultPath }
                return
            }
            if ($view.CancelSource) { $view.CancelSource.Dispose(); $view.CancelSource = $null }
            $view.FullActive = $false
            $view.Location.Text = ''
            if ($view.StopRequested -or $failure -or !$items.Count) {
                if ($context.ResultPath) { $null = Remove-PcGuiFullResult $context.ResultPath }
                $view.Status.Text = if ($view.StopRequested) { 'Поиск остановлен.' }
                                    elseif ($failure) { $failure }
                                    else { 'Поиск не вернул результат.' }
            } else {
                $report = $items[0]
                $expectedResult = !$context.Full -or ($report.PSObject.Properties['FullResultPath'] -and
                    ($report.FullResultPath -eq $context.ResultPath -or (!$report.FullResultPath -and $report.Matches -eq 0)))
                if (!$expectedResult) {
                    $null = Remove-PcGuiFullResult $context.ResultPath
                    $view.Status.Text = 'Не удалось открыть результаты полного поиска.'
                } else {
                    Set-PcGuiSearchResult $view $report $context
                }
            }
            $view.StopRequested = $false
            Update-PcGuiSearchControls
            if ($view.ClosePending) { $view.Window.Close() }
        } @{ Window=$search.Window; Mode=$mode; Combined=$combined; Full=$full; ResultPath=$resultPath }
        Update-PcGuiSearchControls
    } catch {
        if ($search.CancelSource) { $search.CancelSource.Dispose(); $search.CancelSource = $null }
        if ($resultPath) { $null = Remove-PcGuiFullResult $resultPath }
        $search.FullActive = $false
        $search.Status.Text = $_.Exception.GetBaseException().Message
        Update-PcGuiSearchControls
    }
}

function Move-PcGuiSearchPage([int]$Offset) {
    $search = $script:PcGui.Search
    if (!$search -or !$search.ResultPath -or $search.PageLoading -or $search.CancelSource) { return }
    $page = $search.Page + $Offset
    if ($page -lt 1 -or $page -gt $search.TotalPages) { return }
    $search.PageLoading = $true
    $search.Status.Text = 'Открываем страницу {0:N0}…' -f $page
    Update-PcGuiSearchControls
    try {
        Start-PcGuiWork 'FileSearchPage' 'FileSearchPage' @{
            ResultPath=$search.ResultPath; Page=$page; Roots=@($search.Roots)
            Note=$search.ResultNote; IsPartial=$search.IsPartial; Checked=$search.Checked
        } {
            param($items,$context,$failure)
            $view = $script:PcGui.Search
            if (!$view -or $view.Window -ne $context.Window -or $view.ResultPath -ne $context.ResultPath) { return }
            $view.PageLoading = $false
            if ($view.ClosePending) { $view.Window.Close(); return }
            if ($failure -or !$items.Count) {
                $view.Status.Text = if ($failure) { $failure } else { 'Страница недоступна.' }
            } elseif ($items[0].FullResultPath -ne $context.ResultPath) {
                $view.Status.Text = 'Страница не относится к текущему поиску.'
            } else {
                Set-PcGuiSearchResult $view $items[0] $context
            }
            Update-PcGuiSearchControls
        } @{ Window=$search.Window; Mode='Duplicates'; Combined=$true; Full=$true; ResultPath=$search.ResultPath }
    } catch {
        $search.PageLoading = $false
        $search.Status.Text = $_.Exception.GetBaseException().Message
        Update-PcGuiSearchControls
    }
}

function Add-PcGuiSearchSelection {
    $search = $script:PcGui.Search
    if (!$search -or !$search.Add.IsEnabled) { return }
    $groups = @{}
    $added = $unavailable = $limit = 0
    foreach ($row in $search.Grid.SelectedItems) {
        $volume = Get-PcGuiSearchRowVolume $search $row
        if (!$volume) { $unavailable++; continue }
        if (!$groups.ContainsKey($volume.VolumeId)) {
            $groups[$volume.VolumeId] = @{ Volume=$volume; Rows=[Collections.Generic.List[object]]::new() }
        }
        $groups[$volume.VolumeId].Rows.Add($row)
    }
    $counts = @(foreach ($group in ($groups.Values | Sort-Object { $_.Volume.Letter })) {
        $result = Add-PcGuiRowsToCart $group.Volume ($group.Rows.ToArray()) -FromSearch
        $added += $result.Added
        $unavailable += $result.Unavailable
        $limit += $result.Limit
        '{0}: — {1}' -f $group.Volume.Letter,$result.Count
    })
    $text = "Добавлено: $added."
    if ($counts.Count) { $text += ' В плане ' + ($counts -join ', ') + '.' }
    if ($unavailable) { $text += " Только для просмотра: $unavailable." }
    if ($limit) { $text += " Лимит 200 файлов на диск. Не добавлено: $limit." }
    if ($added -gt 0) { $text += ' Для проверки открой «План очистки» в главном окне.' }
    $search.Status.Text = $text
    Set-PcGuiStatus $text
    Update-PcGuiControls
}

function Show-PcGuiSearch {
    if (!$script:PcGui.Volume) { return }
    $window = Import-PcGuiWindow 'SearchWindow.xaml'
    $window.Owner = $script:PcGui.Window
    if ($window.Owner.Icon) { $window.Icon = $window.Owner.Icon }
    $volume = $script:PcGui.Volume
    $folder = if ($script:PcGui.CurrentPath -and $script:PcGui.FolderAvailable) { $script:PcGui.CurrentPath } else { $volume.Root }
    $search = @{
        Window=$window; Volume=$volume; Folder=$folder; Type=$window.FindName('SearchType'); Scope=$window.FindName('SearchScope')
        Roots=@(Get-PcGuiSearchRoots)
        Start=$window.FindName('StartSearchButton'); Stop=$window.FindName('StopSearchButton'); Grid=$window.FindName('SearchGrid')
        Hint=$window.FindName('ScopeHint'); Status=$window.FindName('SearchStatus'); Summary=$window.FindName('SearchSummary')
        Progress=$window.FindName('SearchProgress'); Add=$window.FindName('SearchAddButton'); Copy=$window.FindName('CopyPathButton')
        Location=$window.FindName('SearchLocation'); PageBar=$window.FindName('SearchPageBar'); PageText=$window.FindName('SearchPageText')
        PrevPage=$window.FindName('PrevSearchPageButton'); NextPage=$window.FindName('NextSearchPageButton')
        CancelSource=$null; ProgressData=$null; FullActive=$false; StopRequested=$false; ClosePending=$false
        PageLoading=$false; ResultPath=''; Page=0; TotalPages=0; ResultNote=''; IsPartial=$false; Checked=0
    }
    $script:PcGui.Search = $search
    $search.Type.Add_SelectionChanged({ Reset-PcGuiSearchView })
    $search.Scope.Add_SelectionChanged({ Reset-PcGuiSearchView })
    $search.Grid.Add_SelectionChanged({ Update-PcGuiSearchControls })
    $search.Start.Add_Click({ Start-PcGuiFileSearch })
    $search.Stop.Add_Click({ Stop-PcGuiFileSearch })
    $search.Add.Add_Click({ Add-PcGuiSearchSelection })
    $search.PrevPage.Add_Click({ Move-PcGuiSearchPage -1 })
    $search.NextPage.Add_Click({ Move-PcGuiSearchPage 1 })
    $window.Add_Closing({
        param($sender,$e)
        $view = $script:PcGui.Search
        if (!$view -or (!$view.PageLoading -and (!$view.CancelSource -or !$view.FullActive))) { return }
        $e.Cancel = $true
        $view.ClosePending = $true
        if ($view.PageLoading) { $view.Status.Text = 'Ожидаем завершения чтения страницы…' }
        else { Stop-PcGuiFileSearch }
    })
    $search.Copy.Add_Click({
        $view = $script:PcGui.Search
        if ($view.Grid.SelectedItem) {
            try {
                [Windows.Clipboard]::SetText($view.Grid.SelectedItem.Path)
                $view.Status.Text = 'Полный путь скопирован.'
            } catch { $view.Status.Text = 'Не удалось скопировать путь. Выдели его в поле и нажми Ctrl+C.' }
        }
    })
    Reset-PcGuiSearchView
    try { [void]$window.ShowDialog() }
    finally {
        Stop-PcGuiFileSearch
        Clear-PcGuiSearchResult $search
        $script:PcGui.Search = $null
        Update-PcGuiControls
    }
}
