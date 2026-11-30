function Format-PcGuiReviewSize([long] $Bytes) {
    if ($Bytes -ge 1TB) { return ('{0:N2} ТБ' -f ($Bytes / 1TB)) }
    if ($Bytes -ge 1GB) { return ('{0:N2} ГБ' -f ($Bytes / 1GB)) }
    if ($Bytes -ge 1MB) { return ('{0:N2} МБ' -f ($Bytes / 1MB)) }
    if ($Bytes -ge 1KB) { return ('{0:N2} КБ' -f ($Bytes / 1KB)) }
    return ('{0:N0} Б' -f $Bytes)
}

function New-PcGuiReviewTable([object[]] $Files, [object[]] $Sources, [bool] $InitiallyChecked) {
    $table = [Data.DataTable]::new('ReviewCandidates')
    $table.CaseSensitive = $false
    $table.Locale = [Globalization.CultureInfo]::InvariantCulture
    [void] $table.Columns.Add('Number', [int])
    [void] $table.Columns.Add('Marked', [bool])
    [void] $table.Columns.Add('Path', [string])
    [void] $table.Columns.Add('FileName', [string])
    [void] $table.Columns.Add('Bytes', [long])
    [void] $table.Columns.Add('SizeLabel', [string])
    [void] $table.Columns.Add('Source', [string])
    [void] $table.Columns.Add('SourceDetail', [string])
    [void] $table.Columns.Add('ModifiedOrder', [datetime])
    [void] $table.Columns.Add('ModifiedLabel', [string])

    $labels = [Collections.Generic.Dictionary[string,string]]::new([StringComparer]::OrdinalIgnoreCase)
    $details = [Collections.Generic.Dictionary[string,string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($source in $Sources) {
        if ($source.Id -and $source.Label) {
            $labels[[string] $source.Id] = [string] $source.Label
            if ($source.PSObject.Properties['Reason'] -and $source.Reason) { $details[[string] $source.Id] = [string] $source.Reason }
        }
    }

    $table.BeginLoadData()
    try {
        for ($i = 0; $i -lt $Files.Count; $i++) {
            $file = $Files[$i]
            [long] $length = $file.Bytes
            if ($length -lt 0) { throw 'У одного из файлов некорректный размер. Построй план заново.' }
            $rule = [string] $file.Rule
            $label = if ($rule -eq '__manual__') { 'Ручной выбор' } elseif ($labels.ContainsKey($rule)) { $labels[$rule] } else { $rule }
            $detail = if ($details.ContainsKey($rule)) { $details[$rule] } else { $label }
            $modified = [DateTimeOffset]::MinValue
            $modifiedOrder = [DBNull]::Value
            $modifiedLabel = '—'
            if ($file.PSObject.Properties['ModifiedUtc'] -and
                [DateTimeOffset]::TryParse([string] $file.ModifiedUtc, [Globalization.CultureInfo]::InvariantCulture,
                    [Globalization.DateTimeStyles]::AllowWhiteSpaces, [ref] $modified)) {
                $modifiedOrder = $modified.UtcDateTime
                $modifiedLabel = $modified.ToLocalTime().ToString('dd.MM.yyyy HH:mm')
            }
            [void] $table.Rows.Add([object[]] @($i, $InitiallyChecked, [string] $file.Path, [IO.Path]::GetFileName($file.Path), $length,
                (Format-PcGuiReviewSize $length), $label, $detail, $modifiedOrder, $modifiedLabel))
        }
    } finally {
        $table.EndLoadData()
    }
    return ,$table
}

function Get-PcGuiReviewRowFilter([string] $Text) {
    $query = $Text.Trim()
    if (!$query) { return '' }
    $escaped = [Text.StringBuilder]::new()
    foreach ($character in $query.ToCharArray()) {
        switch ($character) {
            "'" { [void] $escaped.Append("''") }
            '[' { [void] $escaped.Append('[[]') }
            ']' { [void] $escaped.Append('[]]') }
            '*' { [void] $escaped.Append('[*]') }
            '%' { [void] $escaped.Append('[%]') }
            default { [void] $escaped.Append($character) }
        }
    }
    return ("[Path] LIKE '%{0}%' OR [Source] LIKE '%{0}%'" -f $escaped.ToString())
}

function Show-PcGuiPlanReview {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [Windows.Window] $Owner,
        [Parameter(Mandatory)] $Plan,
        [Parameter(Mandatory)] $Volume,
        [switch] $InitiallyChecked,
        [switch] $Recommended
    )

    [object[]] $files = $Plan.Files
    if ($files.Count -eq 0) { return $null }
    $table = New-PcGuiReviewTable -Files $files -Sources $Plan.Sources -InitiallyChecked ([bool] $InitiallyChecked)
    $view = $table.DefaultView
    $view.AllowNew = $false
    $view.AllowDelete = $false
    $view.Sort = 'Bytes DESC, Number ASC'

    $xaml = [IO.File]::OpenRead((Join-Path $PSScriptRoot 'ReviewWindow.xaml'))
    try { $dialog = [Windows.Markup.XamlReader]::Load($xaml) } finally { $xaml.Dispose() }
    $dialog.Owner = $Owner
    if ($Owner.Icon) { $dialog.Icon = $Owner.Icon }
    $volumeNote = $dialog.FindName('VolumeNote')
    $volumeNote.Text = (('Выбранные файлы переместятся в карантин на том же диске ({0}). ' +
        'Место можно освободить отдельным удалением из карантина.') -f $Volume.Root)
    if ($Plan.PSObject.Properties['VolumeRoots'] -and $Plan.VolumeRoots.Count -gt 1) {
        $volumeNote.Text = ('Диски {0}. Для каждого отмеченного файла карантин находится на исходном диске. ' +
            'Место можно освободить отдельным удалением из карантина.') -f ($Plan.VolumeRoots -join ' и ')
    }
    if ($Recommended) {
        $dialog.FindName('ReviewTitle').Text = if ($Plan.PSObject.Properties['ReviewTitle'] -and $Plan.ReviewTitle) { $Plan.ReviewTitle }
            else { 'Что предлагает быстрая очистка' }
        $dialog.FindName('SelectedReason').Visibility = 'Visible'
        $volumeNote.Text = 'Сними отметки с файлов, которые хочешь оставить. ' + $volumeNote.Text
    }
    if ($Plan.PSObject.Properties['IsLimited'] -and $Plan.IsLimited) {
        $volumeNote.Text += ' План частичный из-за лимита сканирования.'
    }
    if ($Plan.PSObject.Properties['ManualSkipped'] -and $Plan.ManualSkipped.Count) {
        $volumeNote.Text += if ($Recommended) { ' Часть папок или файлов пропущена.' }
            else { ' Недоступных или защищённых файлов вне плана: {0}.' -f $Plan.ManualSkipped.Count }
    }
    $grid = $dialog.FindName('CandidateList')
    $filterBox = $dialog.FindName('FilterBox')
    $markFiltered = $dialog.FindName('MarkFilteredButton')
    $markAll = $dialog.FindName('MarkAllButton')
    $clear = $dialog.FindName('ClearButton')
    $visibleCount = $dialog.FindName('MatchesCount')
    $summary = $dialog.FindName('SelectionSummary')
    $accept = $dialog.FindName('AcceptButton')

    $grid.ItemsSource = $view
    $grid.SelectedIndex = 0
    $marked = [Collections.BitArray]::new($files.Count, [bool] $InitiallyChecked)
    $state = @{ Selected = 0; Bytes = [long] 0; InBatch = $false }
    if ($InitiallyChecked) {
        $state.Selected = $files.Count
        foreach ($file in $files) { $state.Bytes += [long] $file.Bytes }
    }
    $formatBytes = ${function:Format-PcGuiReviewSize}
    $buildFilter = ${function:Get-PcGuiReviewRowFilter}
    $refreshSummary = {
        $summary.Text = ('Отмечено {0:N0} из {1:N0} · {2}' -f $state.Selected, $files.Count, (& $formatBytes $state.Bytes))
        $summary.ToolTip = ('{0:N0} байт в выбранных файлах' -f $state.Bytes)
        $accept.IsEnabled = $state.Selected -gt 0
        $clear.IsEnabled = $state.Selected -gt 0
        $markAll.IsEnabled = $state.Selected -lt $files.Count
    }.GetNewClosure()
    $changeCount = {
        param([int] $Index, [bool] $Selected)
        if ($marked[$Index] -eq $Selected) { return }
        $marked[$Index] = $Selected
        $difference = if ($Selected) { 1 } else { -1 }
        $state.Selected += $difference
        $state.Bytes += ([long] $files[$Index].Bytes * $difference)
    }.GetNewClosure()
    $applyFilter = {
        $expression = & $buildFilter $filterBox.Text
        if ($view.RowFilter -cne $expression) { $view.RowFilter = $expression }
        $visibleCount.Text = ('Показано {0:N0} из {1:N0}' -f $view.Count, $files.Count)
        $markFiltered.IsEnabled = $view.Count -gt 0 -and $filterBox.Text.Trim().Length -gt 0
    }.GetNewClosure()
    $setMarks = {
        param([bool] $OnlyFiltered, [bool] $Selected)
        & $applyFilter
        if ($OnlyFiltered) {
            $targets = [Collections.Generic.List[Data.DataRow]]::new($view.Count)
            foreach ($rowView in $view) { $targets.Add($rowView.Row) }
        } else {
            $targets = $table.Rows
        }
        $state.InBatch = $true
        $table.BeginLoadData()
        try {
            foreach ($row in $targets) {
                if ([bool] $row['Marked'] -eq $Selected) { continue }
                $row['Marked'] = $Selected
                & $changeCount ([int] $row['Number']) $Selected
            }
        } finally {
            try { $table.EndLoadData() } finally { $state.InBatch = $false }
        }
        & $refreshSummary
    }.GetNewClosure()
    & $refreshSummary
    & $applyFilter

    # The table is populated and bound before attaching any change listeners.
    $columnChanged = [Data.DataColumnChangeEventHandler] {
        param($sender, $eventArgs)
        if (!$state.InBatch -and $eventArgs.Column.ColumnName -eq 'Marked') {
            & $changeCount ([int] $eventArgs.Row['Number']) ([bool] $eventArgs.ProposedValue)
            & $refreshSummary
        }
    }.GetNewClosure()
    $table.add_ColumnChanged($columnChanged)

    $filterTimer = [Windows.Threading.DispatcherTimer]::new([Windows.Threading.DispatcherPriority]::Background)
    $filterTimer.Interval = [TimeSpan]::FromMilliseconds(160)
    $filterTick = [EventHandler] {
        $filterTimer.Stop()
        & $applyFilter
    }.GetNewClosure()
    $filterTimer.add_Tick($filterTick)
    $filterBox.add_TextChanged({ $filterTimer.Stop(); $filterTimer.Start() }.GetNewClosure())
    $markFiltered.add_Click({ & $setMarks $true $true }.GetNewClosure())
    $markAll.add_Click({ & $setMarks $false $true }.GetNewClosure())
    $clear.add_Click({ & $setMarks $false $false }.GetNewClosure())
    $accept.add_Click({ if ($state.Selected -gt 0) { $dialog.DialogResult = $true } }.GetNewClosure())

    try { $confirmed = $dialog.ShowDialog() } finally {
        $filterTimer.Stop()
        $filterTimer.remove_Tick($filterTick)
        $table.remove_ColumnChanged($columnChanged)
    }
    if ($confirmed -ne $true) { return $null }
    $chosen = [Collections.Generic.List[object]]::new($state.Selected)
    for ($i = 0; $i -lt $files.Count; $i++) {
        if ($marked[$i]) { $chosen.Add($files[$i]) }
    }
    if ($chosen.Count -gt 0) { return [pscustomobject] @{ Files = $chosen.ToArray() } }
    return $null
}
