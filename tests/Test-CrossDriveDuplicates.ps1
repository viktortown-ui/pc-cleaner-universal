param([Parameter(Mandatory)][string]$Package, [string]$SecondDriveTestRoot)
$ErrorActionPreference='Stop'
Set-StrictMode -Version 2

Add-Type -Path (Join-Path $package 'PcCleaner.Native.dll')
. (Join-Path $package 'GuiBackend.ps1')
$realFullSearch = ${function:Get-PcFullDuplicateSearch}
$uuid = [Guid]::NewGuid().ToString('N')
$cOwned = Join-Path $PSScriptRoot ('full66-backend-' + $uuid)
if (!$SecondDriveTestRoot) { throw 'Provide -SecondDriveTestRoot on D: for this C/D integration test.' }
$secondRoot = (Resolve-Path -LiteralPath $SecondDriveTestRoot).ProviderPath
if ([IO.Path]::GetPathRoot($PSScriptRoot) -ne 'C:\' -or [IO.Path]::GetPathRoot($secondRoot) -ne 'D:\') {
    throw 'Place the main fixture on C: and the second fixture on D:.'
}
$dOwned = Join-Path $secondRoot ('full66-backend-' + $uuid)
$cFiles = Join-Path $cOwned 'C sample'
$dFiles = Join-Path $dOwned 'D sample'
$phases = [Collections.Generic.HashSet[string]]::new()
$cancelPhase = ''
$cancelSource = [Threading.CancellationTokenSource]::new()

function Assert-FullQa([bool]$Ok,[string]$Message) { if (!$Ok) { throw $Message } }

function Get-PcFullDuplicateSearch {
    param([string[]]$Paths,$Index,[Threading.CancellationToken]$Cancellation,[string[]]$ExcludeDirectory,
          [System.Collections.IDictionary]$ExpectedVolumeIds,[scriptblock]$OnProgress)
    Assert-FullQa (($Paths -join '|') -eq 'C:\|D:\') 'Unexpected full search roots'
    $forward = $OnProgress
    $relay = {
        param($sample)
        [void]$phases.Add($sample.Phase)
        & $forward $sample
        if ($sample.Phase -eq $cancelPhase) { $cancelSource.Cancel() }
    }.GetNewClosure()
    $arguments = @{ Paths=@($cFiles,$dFiles); Index=$Index; Cancellation=$Cancellation
        ExcludeDirectory=$ExcludeDirectory; ExpectedVolumeIds=$ExpectedVolumeIds; OnProgress=$relay }
    & $realFullSearch @arguments
}

function Remove-FullQaFolder([string]$Path,[string]$Parent) {
    if (![IO.Directory]::Exists($Path)) { return }
    $dir = Get-Item -LiteralPath $Path -Force
    if ($dir.FullName -cne $Path -or $dir.Parent.FullName -ne $Parent -or $dir.Name -cne ('full66-backend-' + $uuid) -or
        ($dir.Attributes -band [IO.FileAttributes]::ReparsePoint)) { throw 'Unsafe scratch target' }
    Remove-Item -LiteralPath $dir.FullName -Recurse -Force
}

try {
    $null = [IO.Directory]::CreateDirectory($cFiles)
    $null = [IO.Directory]::CreateDirectory($dFiles)
    $script:PcLocal = $cOwned
    $script:PcFullSearchIndexDirectory = Join-Path $cOwned 'PC_Cleaner_Duplicate_Search'
    $roots = @(Get-PcLocalVolumes | Where-Object Letter -in @('C','D') | Sort-Object Letter)
    Assert-FullQa ($roots.Count -eq 2 -and $roots[0].CanClean -and $roots[1].CanClean) 'Physical C and D NTFS required'
    $bytes = [byte[]]::new(1200000)
    $bytes[0] = 58
    [IO.File]::WriteAllBytes((Join-Path $cFiles 'identical C.bin'),$bytes)
    [IO.File]::WriteAllBytes((Join-Path $dFiles 'identical D.bin'),$bytes)
    $bytes[1] = 124
    [IO.File]::WriteAllBytes((Join-Path $dFiles 'different bytes.bin'),$bytes)
    for ($i=0;$i -lt 2100;$i++) {
        [IO.File]::WriteAllBytes((Join-Path $cFiles ('c-empty-{0:D3}.tmp' -f $i)),[byte[]]@())
        [IO.File]::WriteAllBytes((Join-Path $dFiles ('d-empty-{0:D3}.tmp' -f $i)),[byte[]]@())
    }
    $request = @{
        Full=$true; Mode='Duplicates'; Volume=$roots[0]; Path='C:\'; Roots=$roots
        ResultPath=(Get-PcGuiNewFullResultPath); Cancellation=$cancelSource.Token
        Progress=[hashtable]::Synchronized(@{Latest=$null})
    }
    $one = Invoke-PcGuiBackend 'FileSearch' $request
    Assert-FullQa ($one.Groups -eq 2 -and $one.CrossGroups -eq 2 -and $one.Matches -eq 4202) 'Incorrect physical duplicate totals'
    Assert-FullQa ($one.Rows.Count -eq 500 -and $one.Page -eq 1 -and $one.TotalPages -eq 9) 'Incorrect first full page'
    Assert-FullQa ($phases.SetEquals([string[]]@('Scan','Index','Hash','Results'))) 'Missing progress phase'
    $paths = @($one.Rows.Path) + @(foreach ($n in 2..9) {
        $page = Invoke-PcGuiBackend 'FileSearchPage' @{ ResultPath=$one.FullResultPath; Page=$n; Roots=$roots
            Checked=$one.Checked; Note=$one.Note; IsPartial=$one.IsPartial }
        $size = if ($n -eq 9) { 202 } else { 500 }
        Assert-FullQa ($page.Rows.Count -eq $size -and $page.Page -eq $n -and $page.Matches -eq 4202) 'Incorrect reopened full page'
        $page.Rows.Path
    })
    Assert-FullQa (@($paths | Select-Object -Unique).Count -eq 4202) 'Missing or repeated result rows'
    Assert-FullQa (@($one.Rows | Where-Object { $_.Name -like 'identical *' -and $_.CanStage }).Count -eq 2) 'Guards missing on real duplicates'
    Remove-PcGuiFullResult $one.FullResultPath
    Assert-FullQa (![IO.File]::Exists($one.FullResultPath)) 'Closed index was not removed'

    $request.ResultPath = Get-PcGuiNewFullResultPath
    $cancelPhase = 'Index'
    $ended = $false
    try { $null = Invoke-PcGuiBackend 'FileSearch' $request }
    catch {
        if (!$cancelSource.IsCancellationRequested) { throw }
        $ended = $true
    }
    Assert-FullQa ($ended -and ![IO.File]::Exists($request.ResultPath)) 'Cancel failed or left the index behind'
    Write-Output 'PASS physical C/D full backend, empty-file group, 4202 results across pages, scan phases, cancellation and index removal.'
} finally {
    $cancelSource.Dispose()
    Remove-FullQaFolder $cOwned $PSScriptRoot
    Remove-FullQaFolder $dOwned $secondRoot
}
