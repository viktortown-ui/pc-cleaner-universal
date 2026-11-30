param([Parameter(Mandatory)][string]$Package)
# Cross-runspace GUI/backend fixture. This script never opens a window or touches the normal workspace state.
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$script:guiSource = $Package
$script:caseId = [guid]::NewGuid().ToString('N')
$script:fixture = Join-Path $PSScriptRoot ('gui-backend-qa-' + $script:caseId)
$script:testState = Join-Path $script:fixture 'state'
$script:pool = [RunspaceFactory]::CreateRunspacePool(1, 3)
$script:pool.Open()

function Assert-GuiBridge($Condition, [string] $Message) {
    if (!$Condition) { throw $Message }
}

function Invoke-TestGuiWorker([string] $Operation, $Request) {
    $worker = [PowerShell]::Create()
    try {
        $worker.RunspacePool = $script:pool
        [void] $worker.AddScript({
            param([string] $Program, [string] $OwnedState, [string] $Verb, $Argument)
            Set-StrictMode -Version 2
            $ErrorActionPreference = 'Stop'
            if (-not ('PcCleaner6Volumes.VolumeApi' -as [type])) {
                Add-Type -Path (Join-Path $Program 'PcCleaner.Native.dll')
            }
            . (Join-Path $Program 'GuiBackend.ps1')
            $script:PcHomeStatePath = $OwnedState
            $script:PcStatePath = $OwnedState
            Invoke-PcGuiBackend $Verb $Argument
        }.ToString(), $true).AddArgument($script:guiSource).AddArgument($script:testState).AddArgument($Operation).AddArgument($Request)
        $job = $worker.BeginInvoke()
        if (!$job.AsyncWaitHandle.WaitOne(15000)) { throw 'Backend job exceeded fixture test deadline' }
        $worker.EndInvoke($job) | ForEach-Object { $_ }
    } finally { $worker.Dispose() }
}

$tokens = $null
$parseErrors = $null
$ast = [Management.Automation.Language.Parser]::ParseFile((Join-Path $script:guiSource 'PcCleaner.Gui.ps1'), [ref] $tokens, [ref] $parseErrors)
Assert-GuiBridge ($parseErrors.Count -eq 0) 'Integrated GUI script did not parse'
$reviewFunction = $ast.Find({ param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Invoke-PcGuiBatchedReview' }, $false)
Assert-GuiBridge ($null -ne $reviewFunction) 'Integrated plan review function not found'
. ([scriptblock]::Create($reviewFunction.Extent.Text))

$script:PcGui = @{ Window = [object]::new() }
$script:approval = @()
$script:handoff = $null
function Show-PcGuiPlanReview($Owner, $Plan, $Volume, [switch] $InitiallyChecked, [switch] $Recommended) {
    Assert-GuiBridge ([object]::ReferenceEquals($Owner, $script:PcGui.Window) -and $InitiallyChecked) 'GUI did not mark explicitly staged manual plan'
    return [pscustomobject] @{ Files = @($Plan.Files | Where-Object Path -CIn $script:approval) }
}
function Get-PcGuiCart($Volume) {}
function Set-PcGuiStatus([string] $Text) {}
function Start-PcGuiWork([string] $Lane, [string] $Operation, $Request, [scriptblock] $Completion, $Context) {
    Assert-GuiBridge ($Lane -eq 'Transfer' -and $Operation -eq 'TransferManual') 'Approval dispatched the wrong backend operation'
    $script:handoff = $Request
}

$madeFixture = $false
try {
    Assert-GuiBridge (![IO.Directory]::Exists($script:fixture)) 'Test fixture path already exists'
    [void] [IO.Directory]::CreateDirectory($script:fixture)
    $madeFixture = $true
    $folder = Join-Path $script:fixture 'source [literal], cache'
    [void] [IO.Directory]::CreateDirectory($folder)
    $approved = Join-Path $folder 'approved.txt'
    $unchecked = Join-Path $folder 'unchecked.txt'
    $changed = Join-Path $folder 'changed.txt'
    $replaced = Join-Path $folder 'replaced.txt'
    $locked = Join-Path $folder 'locked.txt'
    foreach ($file in @($approved, $unchecked, $changed, $replaced, $locked)) { [IO.File]::WriteAllText($file, 'original') }

    $rootDir = [IO.Path]::GetPathRoot($script:fixture)
    $volume = Invoke-TestGuiWorker 'Volumes' @{} | Where-Object Root -CEQ $rootDir | Select-Object -First 1
    Assert-GuiBridge ($volume -and $volume.CanClean) 'Fixture volume was not writable NTFS'
    $folderView = Invoke-TestGuiWorker 'Folder' @{ Path = $folder }
    Assert-GuiBridge ($folderView.Rows.Count -eq 5 -and $folderView.Files -eq 5 -and $folderView.Bytes -eq 40) 'Shallow backend folder result lost items'
    $planResult = Invoke-TestGuiWorker 'ManualPlan' @{ Volume = $volume; Paths = @($approved, $unchecked, $changed, $replaced, $locked) }
    Assert-GuiBridge ($planResult.Plan.Files.Count -eq 5 -and ![IO.Directory]::Exists($script:testState)) 'Backend plan was not read-only or lost rows'
    $originalEntries = @($planResult.Plan.Files | ForEach-Object { $_ })
    $script:approval = @($approved, $changed, $replaced, $locked)
    Invoke-PcGuiBatchedReview ([pscustomobject]@{ Batches=@(@{ Volume=$volume; Plan=$planResult.Plan; Rules=$planResult.Rules }); Failures=@() })
    Assert-GuiBridge ($script:handoff.Batches[0].Plan.Files.Count -eq 4 -and $script:handoff.Batches[0].Plan.Bytes -eq 32) 'Integrated review did not reduce plan to approved rows and bytes'
    Assert-GuiBridge ([object]::ReferenceEquals($script:handoff.Batches[0].Plan.Files[0], $originalEntries[0]) -and
        [object]::ReferenceEquals($script:handoff.Batches[0].Plan.Files[1], $originalEntries[2])) 'Integrated review replaced or reserialized original engine entries'
    Assert-GuiBridge (@($script:handoff.Batches[0].Plan.Files | Where-Object Path -CEQ $unchecked).Count -eq 0) 'An unchecked path survived into approval'

    [IO.File]::WriteAllText($changed, 'changed since approval')
    $originalCreated = [IO.File]::GetCreationTimeUtc($replaced)
    $originalWritten = [IO.File]::GetLastWriteTimeUtc($replaced)
    [IO.File]::Move($replaced, (Join-Path $script:fixture 'held-original.txt'))
    [IO.File]::WriteAllText($replaced, 'replaced')
    [IO.File]::SetCreationTimeUtc($replaced, $originalCreated)
    [IO.File]::SetLastWriteTimeUtc($replaced, $originalWritten)
    $lock = [IO.File]::Open($locked, [IO.FileMode]::Open, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
    try { $transfer = Invoke-TestGuiWorker 'TransferManual' $script:handoff } finally { $lock.Dispose() }
    Assert-GuiBridge ($transfer.Location.Path -ceq $script:testState -and $transfer.Result.Done -eq 1 -and
        $transfer.Result.Skipped -eq 3 -and ![IO.File]::Exists($approved)) ('Unexpected guarded transfer result: ' + ($transfer.Result | ConvertTo-Json -Compress -Depth 5))
    Assert-GuiBridge ([IO.File]::ReadAllText($unchecked) -ceq 'original' -and [IO.File]::ReadAllText($locked) -ceq 'original' -and
        [IO.File]::ReadAllText($changed) -ceq 'changed since approval' -and [IO.File]::ReadAllText($replaced) -ceq 'replaced') 'Unchecked, stale, or locked path was affected'
    $vault = Invoke-TestGuiWorker 'Vault' @{}
    Assert-GuiBridge ($vault.Rows.Count -eq 1 -and $vault.Rows[0].Id -ceq $transfer.Result.Batch -and $vault.Rows[0].Files -eq 1) 'GUI vault did not see the exact quarantined object'
    $restored = Invoke-TestGuiWorker 'VaultAction' @{ Batch=$vault.Rows[0]; Action='Restore' }
    Assert-GuiBridge ($restored.Done -eq 1 -and [IO.File]::ReadAllText($approved) -ceq 'original') 'GUI backend failed to restore original selected payload'

    Write-Output 'GUI review-to-backend fixture passed across runspaces with exact engine objects and stale/locked checks.'
} finally {
    $script:pool.Dispose()
    if ($madeFixture -and [IO.Directory]::Exists($script:fixture)) {
        $canonical = (Resolve-Path -LiteralPath $script:fixture).ProviderPath
        if ($canonical -cne $script:fixture -or !$canonical.EndsWith('gui-backend-qa-' + $script:caseId, [StringComparison]::Ordinal) -or
            ([IO.File]::GetAttributes($canonical) -band [IO.FileAttributes]::ReparsePoint)) {
            throw ('Unsafe test fixture cleanup path: ' + $canonical)
        }
        Remove-Item -LiteralPath $canonical -Recurse -Force -ErrorAction Stop
    }
}
