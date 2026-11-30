param([Parameter(Mandatory)][string]$Package, [string]$SecondDriveTestRoot)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2
$program = $Package
Add-Type -Path (Join-Path $program 'PcCleaner.Native.dll')
. (Join-Path $program 'CopyVerifyBackend.ps1')
$suffix = [Guid]::NewGuid().ToString('N')
$state = Join-Path $PSScriptRoot ('copy-verify-backend-' + $suffix)
$targetParent = if ($SecondDriveTestRoot) { (Resolve-Path -LiteralPath $SecondDriveTestRoot).ProviderPath } else { $PSScriptRoot }
$targetState = Join-Path $targetParent ('copy-verify-target-' + $suffix)
$source = Join-Path $state 'Original'
$destination = Join-Path $targetState 'Copy'
$link = Join-Path $source 'redirected'
$held = $null
$rightCase = $null

function Assert-Verify([bool]$Condition, [string]$Message) { if (!$Condition) { throw $Message } }
function Write-Example([string]$Root, [string]$Relative, [string]$Text) {
    $path = Join-Path $Root $Relative
    $null = [IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($path))
    [IO.File]::WriteAllText($path, $Text, [Text.UTF8Encoding]::new($false))
    return $path
}

try {
    $caseName = "Копия [снимок] '23'.txt"
    $leftCase = Write-Example $source ("Документы\" + $caseName) 'case-preserved'
    $rightCase = Write-Example $destination ("ДОКУМЕНТЫ\" + $caseName.ToUpperInvariant()) 'case-preserved'
    [IO.File]::SetLastWriteTimeUtc($rightCase, [DateTime]::UtcNow.AddDays(-4))
    [IO.File]::SetAttributes($rightCase, [IO.FileAttributes]::ReadOnly)
    $null = Write-Example $source 'zero.bin' ''
    $null = Write-Example $destination 'zero.bin' ''
    $null = Write-Example $source 'same-length.txt' 'AAA'
    $null = Write-Example $destination 'same-length.txt' 'BBB'
    $null = Write-Example $source 'different-length.txt' 'A'
    $null = Write-Example $destination 'different-length.txt' 'AAAA'
    $missing = Write-Example $source 'outer\nested\missing.txt' 'source'
    $extra = Write-Example $destination 'extra-folder\extra.txt' 'destination'
    $null = Write-Example $source 'file-or-directory' 'source'
    $null = Write-Example $destination 'file-or-directory\extra-under-type-change.txt' 'destination'
    $null = Write-Example $source 'hard-original.txt' 'hardlinks'
    $null = Write-Example $destination 'hard-original.txt' 'hardlinks'
    $null = New-Item -ItemType HardLink -Path (Join-Path $source 'hard-copy.txt') -Target (Join-Path $source 'hard-original.txt')
    $null = Write-Example $destination 'hard-copy.txt' 'hardlinks'
    $locked = Write-Example $source 'locked.txt' 'held'
    $null = Write-Example $destination 'locked.txt' 'held'
    $hidden = Write-Example $state 'Outside\must-not-read.txt' 'Outside source'
    $null = New-Item -ItemType Junction -Path $link -Target (Join-Path $state 'Outside')
    $null = Write-Example $destination 'redirected\must-not-read.txt' 'Outside destination'
    $before = Get-FileHash -LiteralPath @($leftCase,$rightCase,$missing,$extra,$hidden) | ForEach-Object Hash
    $held = [IO.FileStream]::new($locked,[IO.FileMode]::Open,[IO.FileAccess]::ReadWrite,[IO.FileShare]::None)
    $progress = [hashtable]::Synchronized(@{ Latest=$null })
    $report = Invoke-PcGuiCopyVerify @{ SourcePath=$source; DestinationPath=$destination; Progress=$progress }
    $held.Dispose()
    $held = $null
    Assert-Verify ($report.IsPartial -and !$report.Cancelled) 'Locked file and junction must mark a completed report partial.'
    Assert-Verify ($report.Counts['Identical'] -eq 4 -and $report.Counts['Changed'] -eq 3 -and
        $report.Counts['Extra'] -eq 2 -and $report.Counts['Missing'] -eq 1 -and $report.Counts['Unverified'] -eq 2) (
            ($report.Counts | ConvertTo-Json -Compress) + ' unexpected classification')
    Assert-Verify ($progress.Latest.Phase -eq 'Done' -and $progress.Latest.BytesRead -gt 0) 'No progress or file counters.'
    $page = Read-PcGuiCopyVerifyPage $report 'Identical' 1 500
    $names = @($page.Rows | Where-Object SourcePath -CEQ $leftCase)
    Assert-Verify ($names.Count -eq 1 -and $names[0].DestinationPath -ceq $rightCase) 'Exact side paths or case-preserving match lost.'
    Assert-Verify ((Read-PcGuiCopyVerifyPage $report 'Missing').Rows[0].SourcePath -ceq $missing) 'Wrong missing row.'
    $pages = @(1..4 | ForEach-Object { Read-PcGuiCopyVerifyPage $report 'All' $_ 3 })
    Assert-Verify ($pages[0].TotalPages -eq 4 -and $pages[0].TotalRows -eq 12 -and $pages[0].Rows[0].State -eq 'Missing') 'Wrong totals, ordering or paging.'
    Assert-Verify (@($pages.Rows | Where-Object RelativePath -match 'must-not-read').Count -eq 0) 'Followed a junction.'
    $after = Get-FileHash -LiteralPath @($leftCase,$rightCase,$missing,$extra,$hidden) | ForEach-Object Hash
    Assert-Verify (($before -join '|') -eq ($after -join '|')) 'Inspected contents were mutated.'
    $rejected = $false
    try { $null = Invoke-PcGuiCopyVerify @{ SourcePath=$source; DestinationPath=(Join-Path $source 'outer') } }
    catch { $rejected = $_.Exception.GetBaseException().Message -match 'внутри' }
    Assert-Verify $rejected 'Overlapping compare was not rejected.'
    $rejected = $false
    try { $null = Invoke-PcGuiCopyVerify @{ SourcePath=$link; DestinationPath=$destination } }
    catch { $rejected = $true }
    Assert-Verify $rejected 'A selected junction root was not rejected.'
    $cancel = [Threading.CancellationTokenSource]::new()
    try {
        $cancel.Cancel()
        $paused = Invoke-PcGuiCopyVerify @{ SourcePath=$source; DestinationPath=$destination; Cancellation=$cancel.Token }
        Assert-Verify ($paused.Cancelled -and $paused.IsPartial -and (Read-PcGuiCopyVerifyPage $paused 'All').TotalRows -eq 0) 'Cancellation was not returned as partial.'
    } finally { $cancel.Dispose() }
    $cancelSource = Join-Path $state 'CancellationSource'
    $cancelTarget = Join-Path $targetState 'CancellationTarget'
    $null = Write-Example $cancelSource 'completed.txt' 'Keep this committed result.'
    $null = Write-Example $cancelTarget 'completed.txt' 'Keep this committed result.'
    foreach ($root in @($cancelSource,$cancelTarget)) {
        $large = Write-Example $root 'subfolder\large.bin' ''
        $stream = [IO.File]::OpenWrite($large)
        try { $stream.SetLength(512MB) } finally { $stream.Dispose() }
    }
    $cancel = [Threading.CancellationTokenSource]::new()
    try {
        $callback = [Action[PcCleaner5.CopyVerifyProgress]]{
            param($sample)
            if ($sample.Phase -eq 'Compare' -and $sample.CurrentPath.EndsWith('\large.bin') -and $sample.BytesRead -gt 1MB) {
                $cancel.Cancel()
            }
        }
        $paused = [PcCleaner5.CopyVerifyNative]::Run($cancelSource,$cancelTarget,$cancel.Token,$callback)
        Assert-Verify ($paused.Cancelled -and $paused.BytesRead -gt 1MB -and $paused.IsPartial -and $paused.Counts['Identical'] -eq 1) (
            ('Cancelled={0}, Bytes={1}, Committed={2}' -f $paused.Cancelled,$paused.BytesRead,$paused.Counts['Identical']) +
            ' Did not stop in SHA-256 or did not keep the completed row.'
        )
        $large = Join-Path $cancelTarget 'subfolder\large.bin'
        $stream = [IO.File]::OpenWrite($large)
        $stream.Dispose()
        Write-Output 'PASS mid-file cancellation preserves completed rows and releases the open file handles.'
    } finally { $cancel.Dispose() }
    Write-Output ('PASS read-only filesystem fixtures, SHA-256 matches and differences, exact Unicode/case paths, ' +
        'empty/read-only/hardlink files, type conflict, locks/junctions, overlaps, paging and cancellation.')
} finally {
    if ($held) { $held.Dispose() }
    if (Test-Path -LiteralPath $link) { [IO.Directory]::Delete($link,$false) }
    if ($rightCase -and [IO.File]::Exists($rightCase)) { [IO.File]::SetAttributes($rightCase, [IO.FileAttributes]::Normal) }
    foreach ($root in @($state,$targetState)) {
        if (Test-Path -LiteralPath $root) {
            $entry = Get-Item -LiteralPath $root -Force
            if ($entry.Name -notin @(('copy-verify-backend-' + $suffix), ('copy-verify-target-' + $suffix)) -or
                $entry.Parent.FullName -notin @($PSScriptRoot,$targetParent) -or
                ($entry.Attributes -band [IO.FileAttributes]::ReparsePoint)) { throw 'Unexpected fixture path.' }
            Remove-Item -LiteralPath $entry.FullName -Force -Recurse
        }
    }
}
