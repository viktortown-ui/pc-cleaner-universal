$script:PcProgramRoot = $PSScriptRoot
foreach ($module in @('Compat','Engine','Workspaces','Catalog','ExtraCatalog','Explorer','SearchScan','Duplicates','FullDuplicates','FullSearchGuiBackend','DashboardBackend','RecommendedBackend','DeepCleanupBackend','CopyVerifyBackend')) {
    . (Join-Path $PSScriptRoot ($module + '.ps1'))
}

function Get-PcGuiTreeFolders([string]$Path) {
    $directory = Resolve-PcExplorerDirectory $Path
    $rows = [Collections.Generic.List[object]]::new()
    $clock = [Diagnostics.Stopwatch]::StartNew()
    $limited = $false
    $checked = 0
    foreach ($child in $directory.EnumerateDirectories()) {
        if ($clock.Elapsed.TotalSeconds -ge 4 -or $checked -ge 1500) {
            $limited = $true
            break
        }
        $checked++
        try {
            if (!($child.Attributes -band $script:PcExplorerRedirected)) {
                $rows.Add([pscustomobject]@{ Name=$child.Name; Path=$child.FullName })
            }
        } catch { continue }
    }
    return [pscustomobject]@{ Rows=@($rows.ToArray() | Sort-Object Name); Limited=$limited }
}

function Get-PcGuiVaultContents {
    $warnings = [Collections.Generic.List[string]]::new()
    $rows = [Collections.Generic.List[object]]::new()
    foreach ($location in @(Get-PcWorkspaceLocations)) {
        if (!$location.Path) {
            $warnings.Add(('{0} — {1}' -f $location.LastPath, $location.Status))
            continue
        }
        try {
            foreach ($batch in @(Use-PcWorkspace $location { Get-PcQuarantineBatches })) {
                if ($batch.Error) { $warnings.Add(('{0} — {1}' -f $batch.Path,$batch.Error)); continue }
                if ($batch.Files -le 0 -and $batch.Unknown -le 0) { continue }
                $rows.Add([pscustomobject]@{
                    Id=$batch.Id; Path=$batch.Path; Location=$location; Drive=$location.Root
                    Files=$batch.Files; Bytes=$batch.Bytes; Date=$batch.Date; HasUnknown=($batch.Unknown -gt 0)
                })
            }
        } catch { $warnings.Add(('{0} — {1}' -f $location.Path,(Get-PcErrorText $_))) }
    }
    return [pscustomobject]@{ Rows=@($rows.ToArray() | Sort-Object Date -Descending); Warnings=$warnings.ToArray() }
}

function New-PcGuiSearchRow($Volume, [string]$Path, [long]$Bytes, $Date, [string]$GroupLabel, $Guard) {
    $canStage = $Volume.CanClean -and $null -ne $Guard -and (Test-PcManualPath $Path)
    return [pscustomobject]@{
        Path=$Path; Name=[IO.Path]::GetFileName($Path); Bytes=$Bytes; ModifiedUtc=$Date; GroupLabel=$GroupLabel
        Drive=$Volume.Root.TrimEnd('\'); Volume=$Volume; CanStage=$canStage
        Guard=$(if ($canStage) { @{Token=$Guard.Token; Parent=$Guard.Parent} } else { $null })
    }
}

function Get-PcGuiLargestGuard($Volume, $Item) {
    if (!$Volume.CanClean -or !(Test-PcManualPath $Item.Path)) { return $null }
    $held = $null
    try {
        $held = [PcCleaner5.Native]::HoldDirectory([IO.Path]::GetDirectoryName($Item.Path))
        $stamp = [PcCleaner5.Native]::Inspect($Item.Path,$held)
        if ($stamp.Bytes -eq $Item.Bytes -and $stamp.WrittenUtc -eq $Item.ModifiedUtc) { return $stamp }
    } catch {} finally { if ($held) { $held.Dispose() } }
    return $null
}

function Invoke-PcGuiSearchBackend($Request) {
    if ($Request['Full']) { Invoke-PcGuiFullFileSearch $Request; return }
    $volume = $Request.Volume
    $path = $Request.Path
    $combined = $Request.ContainsKey('Roots') -and $Request.Roots.Count -gt 1
    if (!$combined -and ([IO.Path]::GetPathRoot($path) -ne $volume.Root -or
        ($volume.VolumeId -and (Get-PcLiveVolumeId $path) -ne $volume.VolumeId))) {
        throw 'Диск изменился. Выбери его заново.'
    }
    $progress = $Request.Progress
    $token = $Request.Cancellation
    if ($Request.Mode -eq 'Duplicates') {
        $roots = if ($combined) { $Request.Roots } else { @($volume) }
        $volumesByRoot = @{}
        $checkedVolumeIds = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
        $notes = [Collections.Generic.List[string]]::new()
        $paths = @(foreach ($rootVolume in $roots) {
            if (!$rootVolume.CanClean -or !$rootVolume.VolumeId -or
                (Get-PcLiveVolumeId $rootVolume.Root) -ne $rootVolume.VolumeId) {
                $notes.Add(('{0} недоступен или был заменён' -f $rootVolume.Root))
                continue
            }
            if (!$checkedVolumeIds.Add($rootVolume.VolumeId)) { continue }
            $volumesByRoot[$rootVolume.Root] = $rootVolume
            if ($combined) { $rootVolume.Root } else { $path }
        })
        if (!$paths.Count) { throw 'Для точного поиска нужен доступный локальный несъёмный диск NTFS.' }
        $minimum = if ($Request['MinBytes']) { $Request['MinBytes'] } else { 1MB }
        $arguments = @{
            MaxEntries=$(if ($combined) { 700000 } else { 350000 })
            MaxHashBytes=$(if ($combined) { 32GB } else { 16GB })
            MaxScanSeconds=$(if ($combined) { 75 } else { 50 })
            MaxHashSeconds=$(if ($combined) { 90 } else { 60 })
            MinBytes=$minimum; Cancellation=$token
            OnProgress={
                param($sample)
                $progress['Latest'] = $sample
            }
        }
        if ($paths.Count -gt 1) { $arguments.Paths = $paths } else { $arguments.Path = $paths[0] }
        $report = Get-PcDuplicates @arguments
        $rows = [Collections.Generic.List[object]]::new()
        $number = 0
        $cross = 0
        $total = 0
        foreach ($group in $report.Groups) {
            $token.ThrowIfCancellationRequested()
            $number++
            $total += $group.Members.Count
            if ($combined) {
                $letters = @($group.Members | ForEach-Object { [IO.Path]::GetPathRoot($_.Path) } | Select-Object -Unique)
                if ($letters.Count -gt 1) { $cross++ }
            }
            $label = 'Группа {0}  ·  {1} экз.' -f $number,$group.Members.Count
            foreach ($member in $group.Members) {
                if ($rows.Count -ge 4000) { break }
                $sourceVolume = $volumesByRoot[[IO.Path]::GetPathRoot($member.Path)]
                if ($sourceVolume -and $member.VolumeId -eq $sourceVolume.VolumeId) {
                    $rows.Add((New-PcGuiSearchRow $sourceVolume $member.Path $group.BytesPerFile $member.ModifiedUtc $label $member))
                }
            }
        }
        foreach ($missed in $report.FailedRoots) { $notes.Add(('{0}: {1}' -f $missed.Path,$missed.Problem)) }
        if ($report.ScanLimited) { $notes.Add('достигнут лимит обхода') }
        if ($report.HashLimited) { $notes.Add('достигнут лимит чтения содержимого') }
        if ($report.Skipped) { $notes.Add(('пропущено {0} объектов или кандидатов' -f $report.Skipped)) }
        if ($total -gt $rows.Count) { $notes.Add(('показаны первые {0} из {1} найденных файлов' -f $rows.Count,$total)) }
        return [pscustomobject]@{
            Root=$report.Root; Rows=$rows.ToArray(); Checked=$report.EntriesChecked
            Matches=$total; Groups=$number; CrossGroups=$cross; IsPartial=($report.IsPartial -or $notes.Count -gt 0)
            Note=($notes.ToArray() -join ', ')
        }
    }
    $report = Get-PcGuiLargestFiles -Path $path -OnProgress {
        param($sample)
        $token.ThrowIfCancellationRequested()
        $progress['Latest'] = $sample
    }
    $rows = @(foreach ($item in $report.Items) {
        $token.ThrowIfCancellationRequested()
        New-PcGuiSearchRow $volume $item.Path $item.Bytes $item.ModifiedUtc '' (Get-PcGuiLargestGuard $volume $item)
    })
    return [pscustomobject]@{
        Root=$report.Root; Rows=$rows; Checked=$report.Checked; Matches=$rows.Count; Groups=0; CrossGroups=0
        IsPartial=$report.IsPartial; Note=$report.Notice
    }
}

function Invoke-PcGuiBatchTransfer($Request) {
    $plan = $Request.Plan
    $volume = $Request.Volume
    $rules = $Request.Rules
    $parents = if ($plan.IsManual) {
        @($volume.Root, [IO.Path]::GetDirectoryName($plan.Files[0].Path))
    } else {
        @($rules | ForEach-Object {
            if ($_.PSObject.Properties['QuarantineParent']) { $_.QuarantineParent }
        }) + @($volume.Root)
    }
    $location = Initialize-PcWorkspace -Volume $volume -Parents $parents
    $result = Use-PcWorkspace $location { Invoke-PcQuarantine -Plan $plan -Rules $rules }
    return [pscustomobject]@{ Volume=$volume; Result=$result; Location=$location; Failure='' }
}

function Get-PcGuiKnownRules($Volume) {
    Get-PcCleanupRules -Profile Deep | Where-Object { [IO.Path]::GetPathRoot($_.Root) -eq $Volume.Root }
    Get-PcExtraCleanupRules -Profile Deep -Volumes @($Volume.Root) -VolumeInventory @($Volume)
}

function Invoke-PcGuiBackend([string]$Operation, $Request) {
    switch ($Operation) {
        'Volumes' { Get-PcLocalVolumes; return }
        'Tree' { Get-PcGuiTreeFolders $Request.Path; return }
        'Folder' {
            Get-PcFolderBreakdown -Path $Request.Path -MaxDepth 0 -MaxSeconds 5 -MaxChildren 12000
            return
        }
        'Sizes' {
            Get-PcFolderBreakdown -Path $Request.Path -MaxSeconds 12 -MaxEntries 200000 -MaxChildren 12000
            return
        }
        'FileSearch' { Invoke-PcGuiSearchBackend $Request; return }
        'FileSearchPage' { Invoke-PcGuiFullFileSearchPage $Request; return }
        'DiskOverview' { Invoke-PcGuiDiskOverview $Request; return }
        'RecommendedPlan' { Invoke-PcGuiRecommendedPlan $Request; return }
        'DeepPlan' { Invoke-PcGuiDeepPlan $Request; return }
        'CopyVerify' { Invoke-PcGuiCopyVerify $Request; return }
        'KnownPlan' {
            $volume = $Request.Volume
            $rules = @(Get-PcGuiKnownRules $volume)
            return [pscustomobject]@{ Plan=(New-PcCleanupPlan -Volume $volume -Rules $rules); Rules=$rules }
        }
        'ManualPlan' {
            return [pscustomobject]@{
                Plan=(New-PcManualPlan -Volume $Request.Volume -Paths $Request.Paths -Expected $Request['Expected']); Rules=@()
            }
        }
        'ManualPlans' {
            $failures = [Collections.Generic.List[object]]::new()
            $batches = @(foreach ($batch in $Request.Batches) {
                try {
                    $draft = Invoke-PcGuiBackend 'ManualPlan' $batch
                    [pscustomobject]@{ Volume=$batch.Volume; Plan=$draft.Plan; Rules=$draft.Rules }
                } catch {
                    $failures.Add([pscustomobject]@{ Path=$batch.Volume.Root; Problem=(Get-PcErrorText $_) })
                }
            })
            return [pscustomobject]@{ Batches=$batches; Failures=$failures.ToArray() }
        }
        'Transfer' { Invoke-PcGuiBatchTransfer $Request; return }
        'TransferManual' {
            foreach ($batch in $Request.Batches) {
                try { Invoke-PcGuiBatchTransfer $batch }
                catch {
                    [pscustomobject]@{ Volume=$batch.Volume; Result=$null; Location=$null; Failure=(Get-PcErrorText $_) }
                }
            }
            return
        }
        'Vault' { Get-PcGuiVaultContents; return }
        'VaultAction' {
            Use-PcWorkspace $Request.Batch.Location {
                Invoke-PcQuarantineAction -Id $Request.Batch.Id -Action $Request.Action
            }
            return
        }
        'ImportVault' { Import-PcWorkspaceLocation $Request.Path; return }
        default { throw 'Неизвестная операция интерфейса.' }
    }
}
