param([Parameter(Mandatory)][string]$Package)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName PresentationFramework
. (Join-Path $Package 'ReviewGui.ps1')

function Assert-Review($Condition, [string] $Message) {
    if (!$Condition) { throw $Message }
}

function Find-ReviewCheckBox([Windows.DependencyObject] $Element) {
    if ($Element -is [Windows.Controls.CheckBox]) { return $Element }
    for ($i = 0; $i -lt [Windows.Media.VisualTreeHelper]::GetChildrenCount($Element); $i++) {
        $child = [Windows.Media.VisualTreeHelper]::GetChild($Element, $i)
        $found = Find-ReviewCheckBox $child
        if ($found) { return $found }
    }
}

function Invoke-ReviewClick($Button) {
    if (!$Button.IsEnabled) { throw ('Button is unexpectedly disabled: ' + $Button.Name) }
    $Button.RaiseEvent([Windows.RoutedEventArgs]::new([Windows.Controls.Button]::ClickEvent))
}

$files = @(
    [pscustomobject] @{ Path = 'D:\Fixture\other.tmp'; Bytes = [long] 98; Rule = 'small'; Token = 'original-small' }
    [pscustomobject] @{ Path = "D:\Fixture\[Cache] 50% Bob's.tmp"; Bytes = [long] 512; Rule = 'most'; Token = 'original-large'; ModifiedUtc = '2026-01-17T23:58:00Z' }
)
$sources = @([pscustomobject] @{ Id = 'most'; Label = 'Cache*Lab' }, [pscustomobject] @{ Id = 'small'; Label = 'Other source' })
$plan = [pscustomobject] @{ Files = $files; Sources = $sources }
$volume = [pscustomobject] @{ Root = 'D:\' }

$table = New-PcGuiReviewTable -Files $files -Sources $sources -InitiallyChecked $false
foreach ($literal in @('[CACHE]', '50%', "BOB'S", 'cache*lab', '\[cache]')) {
    $table.DefaultView.RowFilter = Get-PcGuiReviewRowFilter $literal
    Assert-Review ($table.DefaultView.Count -eq 1 -and $table.DefaultView[0].Path -ceq $files[1].Path) ('Literal case-insensitive filter failed: ' + $literal)
}

$owner = [Windows.Window]::new()
$owner.ShowInTaskbar = $false
$owner.WindowStyle = [Windows.WindowStyle]::None
$owner.Opacity = 0
$owner.Width = 1100
$owner.Height = 720
$owner.Show()

try {
    $timer = [Windows.Threading.DispatcherTimer]::new()
    $timer.Interval = [TimeSpan]::FromMilliseconds(265)
    $state = @{ Step = 0; Failure = $null }
    $timer.add_Tick({
        $timer.Stop()
        $dialog = $owner.OwnedWindows[0]
        try {
            $dialog.Opacity = 0
            $list = $dialog.FindName('CandidateList')
            $accept = $dialog.FindName('AcceptButton')
            $filter = $dialog.FindName('FilterBox')
            $summary = $dialog.FindName('SelectionSummary')
            if ($state.Step -eq 0) {
                Assert-Review (!$accept.IsEnabled -and $summary.Text -match '0 .*2') 'Known scan was initially marked'
                Assert-Review ($dialog.FindName('VolumeNote').Text.Contains('D:\')) 'Dialog note did not name actual disk'
                $viewRow = $list.Items[0]
                $list.ScrollIntoView($viewRow)
                $list.UpdateLayout()
                $container = $list.ItemContainerGenerator.ContainerFromItem($viewRow)
                $box = Find-ReviewCheckBox $container
                Assert-Review ($box -and !$box.IsChecked) 'Could not access the unchecked row checkbox'
                $box.SetCurrentValue([Windows.Controls.Primitives.ToggleButton]::IsCheckedProperty, $true)
                Assert-Review ($accept.IsEnabled -and $summary.Text -match '512') 'Single checkbox did not update totals live'
                Invoke-ReviewClick ($dialog.FindName('ClearButton'))
                Assert-Review (!$accept.IsEnabled -and $summary.Text -match '0 .*2') 'Clear all did not clear selection'
                $filter.Text = "50% bOB'S"
            } elseif ($state.Step -eq 1) {
                Assert-Review ($list.Items.Count -eq 1) 'Debounced filter did not update the visible list'
                Invoke-ReviewClick ($dialog.FindName('MarkFilteredButton'))
                Assert-Review ($accept.IsEnabled -and $summary.Text -match '512') 'Filtered marking did not select the matching original row'
                $filter.Text = 'not found test'
            } else {
                Assert-Review ($list.Items.Count -eq 0 -and $accept.IsEnabled -and $summary.Text -match '512') 'Filtering lost hidden selections'
                Invoke-ReviewClick $accept
                return
            }
            $state.Step++
            $timer.Start()
        } catch { $state.Failure = $_; $dialog.Close() }
    }.GetNewClosure())
    $timer.Start()
    $results = @(Show-PcGuiPlanReview -Owner $owner -Plan $plan -Volume $volume)
    $timer.Stop()
    if ($state.Failure) { throw $state.Failure }
    Assert-Review ($results.Count -eq 1 -and $results[0].Files.Count -eq 1 -and
        [object]::ReferenceEquals($results[0].Files[0], $files[1])) 'Dialog did not return exact original engine object once'

    $cancelTimer = [Windows.Threading.DispatcherTimer]::new()
    $cancelTimer.Interval = [TimeSpan]::FromMilliseconds(125)
    $cancelState = @{ Failure = $null }
    $cancelTimer.add_Tick({
        $cancelTimer.Stop()
        $dialog = $owner.OwnedWindows[0]
        try {
            $dialog.Opacity = 0
            Assert-Review ($dialog.FindName('AcceptButton').IsEnabled -and $dialog.FindName('SelectionSummary').Text -match '610') 'Manual staged files not initially marked'
            Invoke-ReviewClick ($dialog.FindName('ClearButton'))
            Invoke-ReviewClick ($dialog.FindName('MarkAllButton'))
            Assert-Review ($dialog.FindName('AcceptButton').IsEnabled -and $dialog.FindName('SelectionSummary').Text -match '610') 'Mark-all selection did not include every row'
            $dialog.Close()
        } catch { $cancelState.Failure = $_; $dialog.Close() }
    }.GetNewClosure())
    $cancelTimer.Start()
    $cancelled = Show-PcGuiPlanReview -Owner $owner -Plan $plan -Volume $volume -InitiallyChecked
    $cancelTimer.Stop()
    if ($cancelState.Failure) { throw $cancelState.Failure }
    Assert-Review ($null -eq $cancelled) 'Modal close returned files instead of cancelling'
    Write-Output ('WPF review checks passed in ' + $PSVersionTable.PSVersion)
} finally {
    $owner.Close()
}
