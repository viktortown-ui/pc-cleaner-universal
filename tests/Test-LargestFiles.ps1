param([Parameter(Mandatory)][string]$Package)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$moduleDirectory = $Package
. (Join-Path $moduleDirectory 'Explorer.ps1')
. (Join-Path $moduleDirectory 'SearchScan.ps1')

function Assert-Largest($Condition, [string] $Message) {
    if (!$Condition) { throw $Message }
}

$suffix = [guid]::NewGuid().ToString('N')
$fixture = Join-Path $PSScriptRoot ('largest-scan-qa-' + $suffix)
$root = Join-Path $fixture 'files [literal], scope'
$wide = Join-Path $fixture 'fair scan scope'
$junction = Join-Path $root 'outside shortcut'
Assert-Largest (![IO.Directory]::Exists($fixture)) 'Refusing existing test fixture'
[void] [IO.Directory]::CreateDirectory($root)
try {
    $map = [ordered] @{
        'root.txt' = 90
        'A\alpha.txt' = 111
        'A\deep\deep.bin' = 444
        'A\tie.bin' = 300
        'B\big.bin' = 901
        'B\tie.bin' = 300
    }
    foreach ($record in $map.GetEnumerator()) {
        $path = Join-Path $root $record.Key
        [void] [IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($path))
        [IO.File]::WriteAllBytes($path, [byte[]]::new($record.Value))
    }
    $progress = [Collections.Generic.List[object]]::new()
    $reports = @(Get-PcGuiLargestFiles -Path $root -Top 3 -OnProgress { param($eventData) $progress.Add($eventData); 'ignored' })
    Assert-Largest ($reports.Count -eq 1) 'Expected one result and isolated progress output'
    $report = $reports[0]
    Assert-Largest ($report.Root -ceq $root -and !$report.IsPartial -and $report.Skipped -eq 0 -and $report.Checked -eq 9) 'Complete result metadata is incorrect'
    Assert-Largest ($report.Items.Count -eq 3 -and $report.Items[0].Bytes -eq 901 -and $report.Items[1].Bytes -eq 444 -and
        $report.Items[2].Path -ceq (Join-Path $root 'A\tie.bin')) 'Size ranking or stable tie break is incorrect'
    Assert-Largest ($report.Items[0].ModifiedUtc.Kind -eq 'Utc' -and $report.Items[0].GroupLabel -eq '') 'Largest-file row metadata is incorrect'
    Assert-Largest ($progress.Count -ge 2 -and $progress[$progress.Count-1].Checked -eq 9) 'Final progress did not report examined entries'
    $exact = Get-PcGuiLargestFiles -Path $root -MaxEntries 9
    Assert-Largest (!$exact.IsPartial -and $exact.Items.Count -eq 6) 'Entry limit marked an exact complete scan partial'
    $shallow = Get-PcGuiLargestFiles -Path $root -MaxDepth 0
    Assert-Largest ($shallow.IsPartial -and $shallow.Items.Count -eq 1 -and $shallow.Items[0].Bytes -eq 90) 'Depth-limited scan entered a child folder'
    $limited = Get-PcGuiLargestFiles -Path $root -MaxEntries 3
    Assert-Largest ($limited.IsPartial -and $limited.Checked -eq 3 -and $limited.Notice) 'Entry-limited scan failed to report a partial result'
    $queueLimited = Get-PcGuiLargestFiles -Path $root -MaxPendingFolders 1
    Assert-Largest ($queueLimited.IsPartial -and $queueLimited.Skipped -gt 0 -and $queueLimited.Notice) 'Pending folder cap was not enforced visibly'
    $timed = Get-PcGuiLargestFiles -Path $root -MaxSeconds 1 -OnProgress {
        param($eventData)
        if ($eventData.Checked -eq 0) { Start-Sleep -Milliseconds 1100 }
    }
    Assert-Largest ($timed.IsPartial -and $timed.Checked -eq 0 -and $timed.Notice) 'Time budget was not reported'

    $external = Join-Path $fixture 'sibling target'
    [void] [IO.Directory]::CreateDirectory((Join-Path $external 'subfolder'))
    [IO.File]::WriteAllBytes((Join-Path $external 'outside.bin'), [byte[]]::new(2048))
    [void] (New-Item -ItemType Junction -Path $junction -Target $external)
    $offlinePath = Join-Path $root 'offline.txt'
    [IO.File]::WriteAllBytes($offlinePath, [byte[]]::new(3072))
    [IO.File]::SetAttributes($offlinePath, [IO.FileAttributes]::Offline)
    $excluded = Get-PcGuiLargestFiles -Path $root
    Assert-Largest ($excluded.IsPartial -and $excluded.Skipped -eq 2 -and $excluded.Items[0].Bytes -eq 901 -and $excluded.Items.Count -eq 6) 'Junction or offline content was measured'
    [IO.File]::SetAttributes($offlinePath, [IO.FileAttributes]::Normal)
    foreach ($invalidPath in @($junction, (Join-Path $junction 'subfolder'), 'HKLM:\', '\\example.invalid\blocked')) {
        $denied = $false
        try { Get-PcGuiLargestFiles -Path $invalidPath | Out-Null } catch { $denied = $true }
        Assert-Largest $denied ('Accepted unsupported or redirected root: ' + $invalidPath)
    }

    $largeBranch = Join-Path $wide 'A early wide folder'
    $otherBranch = Join-Path $wide 'Z later narrow folder'
    [void] [IO.Directory]::CreateDirectory($largeBranch)
    [void] [IO.Directory]::CreateDirectory($otherBranch)
    for ($i = 0; $i -lt 1700; $i++) {
        [IO.File]::WriteAllText((Join-Path $largeBranch ('entry-{0:D4}.txt' -f $i)), 'x')
    }
    $laterFile = Join-Path $otherBranch 'should not starve.bin'
    [IO.File]::WriteAllBytes($laterFile, [byte[]]::new(4096))
    $fair = Get-PcGuiLargestFiles -Path $wide -MaxEntries 500 -Top 1
    Assert-Largest ($fair.IsPartial -and $fair.Checked -eq 500 -and $fair.Items[0].Path -ceq $laterFile) 'Early wide directory starved a later scope branch'
    for ($i = 0; $i -lt 350; $i++) {
        $branch = Join-Path $largeBranch ('branch-{0:D4}' -f $i)
        [void] [IO.Directory]::CreateDirectory($branch)
        [IO.File]::WriteAllText((Join-Path $branch 'one.txt'), 'x')
    }
    $deepBranch = Join-Path $otherBranch 'level 1\level 2\level 3'
    [void] [IO.Directory]::CreateDirectory($deepBranch)
    $deepFile = Join-Path $deepBranch 'should not starve either.bin'
    [IO.File]::WriteAllBytes($deepFile, [byte[]]::new(8192))
    $deepFair = Get-PcGuiLargestFiles -Path $wide -MaxEntries 1000 -Top 1
    Assert-Largest ($deepFair.IsPartial -and $deepFair.Checked -eq 1000 -and $deepFair.Items[0].Path -ceq $deepFile) 'Early nested directory fan-out starved deeper files in another branch'

    $signal = [Threading.ManualResetEventSlim]::new($false)
    $worker = [PowerShell]::Create()
    try {
        [void] $worker.AddScript({
            param($modulePath, $scopePath, $ready)
            . (Join-Path $modulePath 'Explorer.ps1')
            . (Join-Path $modulePath 'SearchScan.ps1')
            $existingDirectoryCheck = ${function:Assert-PcExplorerDirectory}
            function Assert-PcExplorerDirectory($Directory) {
                & $existingDirectoryCheck $Directory
                if ($Directory.Name -eq 'A early wide folder') { $ready.Set(); [Threading.Thread]::Sleep(250) }
            }
            Get-PcGuiLargestFiles -Path $scopePath
        }.ToString()).AddArgument($moduleDirectory).AddArgument($wide).AddArgument($signal)
        $reading = $worker.BeginInvoke()
        Assert-Largest ($signal.Wait(5000)) 'Fixture search did not reach cancellable enumeration'
        $stopping = $worker.BeginStop($null, $null)
        Assert-Largest ($stopping.AsyncWaitHandle.WaitOne(5000)) 'Asynchronous stop timed out'
        $worker.EndStop($stopping)
        $stopped = $false
        try { $worker.EndInvoke($reading) | Out-Null }
        catch {
            $stopped = $_.Exception.GetBaseException() -is [Management.Automation.PipelineStoppedException]
        }
        Assert-Largest ($stopped -and $worker.InvocationStateInfo.State -eq 'Stopped') 'Largest scan did not honor BeginStop'
    } finally {
        $worker.Dispose()
        $signal.Dispose()
    }

    Write-Output ('Largest-file search checks passed in ' + $PSVersionTable.PSVersion)
} finally {
    if ([IO.Directory]::Exists($fixture)) {
        $canonical = (Resolve-Path -LiteralPath $fixture).ProviderPath
        if ($canonical -cne $fixture -or !$canonical.EndsWith('largest-scan-qa-' + $suffix, [StringComparison]::Ordinal) -or
            ([IO.File]::GetAttributes($canonical) -band [IO.FileAttributes]::ReparsePoint)) { throw 'Unsafe fixture cleanup path' }
        if ([IO.Directory]::Exists($junction) -and ([IO.File]::GetAttributes($junction) -band [IO.FileAttributes]::ReparsePoint)) {
            [IO.Directory]::Delete($junction)
        }
        Remove-Item -LiteralPath $canonical -Recurse -Force -ErrorAction Stop
    }
}
