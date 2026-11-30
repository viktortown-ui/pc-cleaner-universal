function Initialize-PcVolumeApi {
    if ('PcCleaner6Volumes.VolumeApi' -as [type]) { return }
    $source = Join-Path $PSScriptRoot 'VolumeNative.cs'
    Add-Type -TypeDefinition ([IO.File]::ReadAllText($source)) -Language CSharp -ErrorAction Stop
}

function Get-PcVolumeFallback {
    try {
        $local = Get-CimInstance -ClassName Win32_Volume -Filter 'DriveLetter IS NOT NULL AND (DriveType = 2 OR DriveType = 3)' -OperationTimeoutSec 10 -ErrorAction Stop
    } catch {
        Write-Verbose ('Сведения о локальных томах недоступны. {0}' -f $_.Exception.Message)
        return
    }
    foreach ($volume in ($local | Sort-Object DriveLetter)) {
        if ($volume.DriveLetter -notmatch '^[A-Z]:$' -or $volume.DriveType -notin 2, 3 -or
            $volume.Capacity -le 0 -or $null -eq $volume.FreeSpace -or -not $volume.FileSystem) { continue }
        $letter = $volume.DriveLetter.Substring(0, 1).ToUpperInvariant()
        $id = $null
        if ($volume.DeviceID -match '^\\\\\?\\Volume(\{[0-9A-F-]{36}\})\\$') {
            $guid = [guid]::Empty
            if ([guid]::TryParseExact($Matches[1], 'B', [ref]$guid) -and $guid -ne [guid]::Empty) {
                $id = '\\?\Volume' + $guid.ToString('B') + '\'
            }
        }
        [pscustomobject]@{
            Root = ('{0}:\' -f $letter)
            Letter = $letter
            Label = [string]$volume.Label
            FileSystem = [string]$volume.FileSystem
            TotalBytes = [uint64]$volume.Capacity
            FreeBytes = [uint64]$volume.FreeSpace
            CanClean = $false
            DriveType = if ($volume.DriveType -eq 3) { 'Fixed' } else { 'Removable' }
            VolumeId = $id
        }
    }
}

function Get-PcLocalVolumes {
    [CmdletBinding()]
    param()

    try {
        Initialize-PcVolumeApi
        [PcCleaner6Volumes.VolumeApi]::List()
    } catch {
        Write-Verbose ('Проверка томов через Windows API недоступна. {0}' -f $_.Exception.Message)
        Get-PcVolumeFallback
    }
}

function Resolve-PcVolumeForPath {
    <#
    .SYNOPSIS
    Looks up the selected drive letter, including for a path that no longer exists.
    .NOTES
    This is a drive lookup. The caller must independently validate filesystem paths and mount boundaries.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$Path,
        [AllowEmptyCollection()][object[]]$Volumes
    )
    if ($Path -match '^[A-Z]:[\\/]') {
        $letter = $Path.Substring(0, 1)
    } else {
        $provider = $null
        $drive = $null
        try {
            $resolved = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Path, [ref]$provider, [ref]$drive)
        } catch {
            Write-Verbose ('Буква диска для пути не определена. {0}' -f $_.Exception.Message)
            return
        }
        if ($provider.Name -ne 'FileSystem' -or $resolved -notmatch '^[A-Z]:\\') { return }
        $letter = $resolved.Substring(0, 1)
    }
    if (-not $PSBoundParameters.ContainsKey('Volumes')) { $Volumes = @(Get-PcLocalVolumes) }
    foreach ($volume in $Volumes) {
        if ($volume.Letter -eq $letter) { return $volume }
    }
}
