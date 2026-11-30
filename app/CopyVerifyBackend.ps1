function Invoke-PcGuiCopyVerify($Request) {
    $progress = $Request['Progress']
    $token = $Request['Cancellation']
    if ($null -eq $token) { $token = [Threading.CancellationToken]::None }
    $onProgress = $null
    if ($null -ne $progress) {
        $onProgress = [Action[PcCleaner5.CopyVerifyProgress]]{
            param($sample)
            $progress['Latest'] = $sample
        }
    }
    return [PcCleaner5.CopyVerifyNative]::Run(
        [string]$Request.SourcePath, [string]$Request.DestinationPath, $token, $onProgress
    )
}

function Read-PcGuiCopyVerifyPage($Report, [string]$State, [long]$Page = 1, [int]$PageSize = 500) {
    return $Report.ReadPage($State, $Page, $PageSize)
}
