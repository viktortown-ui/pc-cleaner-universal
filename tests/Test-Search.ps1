param([Parameter(Mandatory)][string]$Package)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$program = $Package
Add-Type -Path (Join-Path $program 'PcCleaner.Native.dll')
. (Join-Path $program 'GuiBackend.ps1')

function Assert-SearchBackend($Condition, [string]$Message) {
    if (!$Condition) { throw $Message }
}

$fixture = Join-Path $PSScriptRoot ('gui-search-qa-' + [guid]::NewGuid().ToString('N'))
$scope = Join-Path $fixture 'search [literal], folder'
$nested = Join-Path $scope 'deep'
$script:PcHomeStatePath = Join-Path $fixture 'uncreated-state'
$script:PcStatePath = $script:PcHomeStatePath
$probe = [Threading.CancellationTokenSource]::new()
[void][IO.Directory]::CreateDirectory($nested)
try {
    $first = Join-Path $scope 'A duplicate.bin'
    $second = Join-Path $nested 'B duplicate.bin'
    $different = Join-Path $scope 'C same length only.bin'
    $largest = Join-Path $nested 'D largest.bin'
    $protected = Join-Path $scope 'E protected.sys'
    $desiredTime = [DateTime]::new(2025, 11, 1, 12, 0, 0, [DateTimeKind]::Utc)
    $array = [byte[]]::new(1200KB)
    $array[0] = 57
    [IO.File]::WriteAllBytes($first,$array)
    [IO.File]::WriteAllBytes($second,$array)
    $array[$array.Length - 1] = 91
    [IO.File]::WriteAllBytes($different,$array)
    [IO.File]::WriteAllBytes($largest,[byte[]]::new(2MB))
    [IO.File]::SetLastWriteTimeUtc($largest,$desiredTime)
    [IO.File]::WriteAllBytes($protected,[byte[]]::new(3MB))
    $driveRoot = [IO.Path]::GetPathRoot($scope)
    $volume = Invoke-PcGuiBackend 'Volumes' @{} | Where-Object Root -CEQ $driveRoot | Select-Object -First 1
    Assert-SearchBackend ($volume -and $volume.CanClean) 'Expected a writable local NTFS fixture volume'

    $progress = [hashtable]::Synchronized(@{})
    $request = @{ Volume=$volume; Path=$scope; Mode='Duplicates'; Progress=$progress; Cancellation=$probe.Token }
    $duplicateReports = @(Invoke-PcGuiBackend 'FileSearch' $request)
    Assert-SearchBackend ($duplicateReports.Count -eq 1) 'Duplicate operation emitted more than one result'
    $dupes = $duplicateReports[0]
    Assert-SearchBackend ($dupes.Root -ceq $scope -and !$dupes.IsPartial -and $dupes.Groups -eq 1 -and $dupes.Matches -eq 2 -and
        $dupes.Rows.Count -eq 2) ('Unexpected duplicate report: ' + ($dupes | ConvertTo-Json -Compress -Depth 4))
    Assert-SearchBackend (($dupes.Rows.Path -ccontains $first) -and ($dupes.Rows.Path -ccontains $second) -and
        ($dupes.Rows.Path -cnotcontains $different) -and $dupes.Rows[0].GroupLabel -eq $dupes.Rows[1].GroupLabel -and
        $dupes.Rows[0].GroupLabel.Length -gt 0) 'Exact SHA256 grouping did not exclude a same-length file of different contents'
    Assert-SearchBackend ($progress.Latest.Phase -eq 'Hash' -and $progress.Latest.FilesChecked -eq 3) 'Hash progress did not report examined same-size candidates'
    foreach ($row in $dupes.Rows) {
        Assert-SearchBackend ($row.CanStage -and $row.Guard.Token -cmatch '^[a-f0-9]{80}$' -and
            $row.Guard.Parent -cmatch '^[a-f0-9]{40}$' -and $row.Bytes -eq 1200KB) 'Duplicate row did not carry a coherent staging guard'
    }

    $request.Mode = 'Largest'
    $big = Invoke-PcGuiBackend 'FileSearch' $request
    Assert-SearchBackend ($big.Root -ceq $scope -and !$big.IsPartial -and $big.Groups -eq 0 -and $big.Matches -eq 5 -and
        $big.Rows[0].Path -ceq $protected -and $big.Rows[0].Bytes -eq 3MB -and !$big.Rows[0].CanStage -and
        $null -eq $big.Rows[0].Guard) 'Largest mode did not preserve rank or correctly guard a protected path'
    $bigRow = $big.Rows[1]
    Assert-SearchBackend ($bigRow.Path -ceq $largest -and $bigRow.Bytes -eq 2MB -and $bigRow.ModifiedUtc -eq $desiredTime -and
        $bigRow.CanStage -and $bigRow.Guard.Token -cmatch '^[a-f0-9]{80}$' -and $bigRow.Guard.Parent -cmatch '^[a-f0-9]{40}$') 'Largest eligible row did not carry its precise timestamp and guard'
    Assert-SearchBackend ($progress.Latest.Checked -ge 6) 'Largest mode progress did not report examined objects'
    $readOnlyVolume = [pscustomobject] @{ Root=$volume.Root; VolumeId=$volume.VolumeId; CanClean=$false }
    $viewOnly = Invoke-PcGuiBackend 'FileSearch' @{ Volume=$readOnlyVolume; Path=$scope; Mode='Largest'; Progress=$progress; Cancellation=$probe.Token }
    Assert-SearchBackend ($viewOnly.Rows.Count -eq 5 -and @($viewOnly.Rows | Where-Object CanStage).Count -eq 0) 'Read-only volume allowed staging or hid metadata'

    $expected = [Collections.Generic.Dictionary[string,object]]::new([StringComparer]::Ordinal)
    foreach ($row in @($dupes.Rows[0],$dupes.Rows[1],$bigRow)) { $expected.Add($row.Path,$row.Guard) }
    $planInput = @{ Volume=$volume; Paths=@($first,$second,$largest,$different); Expected=$expected }
    $fresh = (Invoke-PcGuiBackend 'ManualPlan' $planInput).Plan
    Assert-SearchBackend ($fresh.IsManual -and $fresh.Files.Count -eq 4 -and $fresh.ManualSkipped.Count -eq 0) ('Exact reviewed search results were not accepted: ' + ($fresh | ConvertTo-Json -Compress -Depth 6))
    foreach ($row in ($fresh.Files | Where-Object { $expected.ContainsKey($_.Path) })) {
        Assert-SearchBackend ($row.Token -ceq $expected[$row.Path].Token -and $row.Parent -ceq $expected[$row.Path].Parent) 'Accepted plan changed a search signature'
    }

    # Keep the replacement's size and timestamps equal, so only file identity proves it changed.
    $creation = [IO.File]::GetCreationTimeUtc($largest)
    [IO.File]::Move($largest,(Join-Path $fixture 'old-largest.bin'))
    $replacement = [byte[]]::new(2MB)
    $replacement[0] = 7
    [IO.File]::WriteAllBytes($largest,$replacement)
    [IO.File]::SetCreationTimeUtc($largest,$creation)
    [IO.File]::SetLastWriteTimeUtc($largest,$desiredTime)
    [IO.File]::WriteAllText($first,'modified since duplicate search')
    $stale = (Invoke-PcGuiBackend 'ManualPlan' $planInput).Plan
    Assert-SearchBackend ($stale.Files.Count -eq 2 -and $stale.Files[0].Path -ceq $second -and $stale.Files[1].Path -ceq $different -and $stale.ManualSkipped.Count -eq 2 -and
        ($stale.ManualSkipped.Path -ccontains $first) -and ($stale.ManualSkipped.Path -ccontains $largest)) 'Guard did not reject changed and replaced search candidates'
    Assert-SearchBackend (![IO.Directory]::Exists($script:PcStatePath) -and [IO.File]::Exists($largest) -and
        [IO.File]::ReadAllText($first) -ceq 'modified since duplicate search') 'Read-only search/plan operations wrote workspace state or fixture payloads'

    $littleA = Join-Path $scope 'little-a.txt'
    $littleB = Join-Path $nested 'little-b.txt'
    $littleOther = Join-Path $nested 'little-not-copy.txt'
    [IO.File]::WriteAllText($littleA,'x')
    [IO.File]::WriteAllText($littleB,'x')
    [IO.File]::WriteAllText($littleOther,'z')
    [IO.File]::WriteAllBytes((Join-Path $scope 'empty-a.txt'),[byte[]]::new(0))
    [IO.File]::WriteAllBytes((Join-Path $scope 'empty-b.txt'),[byte[]]::new(0))
    $request.Mode = 'Duplicates'
    $normalThreshold = Invoke-PcGuiBackend 'FileSearch' $request
    Assert-SearchBackend ($normalThreshold.Groups -eq 0 -and $normalThreshold.Rows.Count -eq 0) 'Default duplicate mode included a tiny file'
    $request.MinBytes = 1
    $anyNonempty = Invoke-PcGuiBackend 'FileSearch' $request
    Assert-SearchBackend ($anyNonempty.Groups -eq 1 -and $anyNonempty.Rows.Count -eq 2 -and
        ($anyNonempty.Rows.Path -ccontains $littleA) -and ($anyNonempty.Rows.Path -ccontains $littleB) -and
        @($anyNonempty.Rows | Where-Object { $_.Bytes -ne 1 }).Count -eq 0) 'One-byte duplicate mode did not find the exact nonempty pair'

    $request.Mode = 'Largest'
    $probe.Cancel()
    $cancelled = $false
    try { Invoke-PcGuiBackend 'FileSearch' $request | Out-Null }
    catch { $cancelled = $_.Exception.GetBaseException() -is [OperationCanceledException] }
    Assert-SearchBackend $cancelled 'Largest backend did not honor cancellation token'
    Write-Output ('GUI largest, exact duplicates, and guarded stale search stage passed in ' + $PSVersionTable.PSVersion)
} finally {
    $probe.Dispose()
    if ([IO.Directory]::Exists($fixture)) {
        $canonical = (Resolve-Path -LiteralPath $fixture).ProviderPath
        if ($canonical -cne $fixture -or $canonical -notmatch '\\gui-search-qa-[a-f0-9]{32}$' -or
            ([IO.File]::GetAttributes($canonical) -band [IO.FileAttributes]::ReparsePoint)) { throw 'Unsafe fixture cleanup path' }
        Remove-Item -LiteralPath $canonical -Recurse -Force -ErrorAction Stop
    }
}
