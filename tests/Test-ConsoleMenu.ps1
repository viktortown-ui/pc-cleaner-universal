param([Parameter(Mandatory)][string]$Package)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$entry = Join-Path (Resolve-Path -LiteralPath $Package).ProviderPath 'PC_Cleaner.ps1'
$version = [regex]::Match([IO.File]::ReadAllText($entry), '(?m)^\$script:PcVersion\s*=\s*''(\d+(?:\.\d+)+)''\r?$').Groups[1].Value
if (!$version) { throw 'Could not determine the packaged application version' }
$fixture = Join-Path $PSScriptRoot ('v6-menu-fixture-' + [guid]::NewGuid().ToString('N'))
$nested = Join-Path $fixture 'descend [literal], leaf'
$file = Join-Path $nested 'menu-probe.txt'
[void] [IO.Directory]::CreateDirectory($nested)
[IO.File]::WriteAllText($file, 'read-only menu probe')
try {
    $start = [Diagnostics.ProcessStartInfo]::new()
    $start.FileName = Join-Path ([Environment]::GetFolderPath('Windows')) 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $start.Arguments = '-NoLogo -NoProfile -STA -ExecutionPolicy Bypass -File "{0}"' -f $entry
    $start.UseShellExecute = $false
    $start.CreateNoWindow = $true
    $start.RedirectStandardInput = $true
    $start.RedirectStandardOutput = $true
    $start.RedirectStandardError = $true
    $process = [Diagnostics.Process]::Start($start)
    try {
        $outputTask = $process.StandardOutput.ReadToEndAsync()
        $errorTask = $process.StandardError.ReadToEndAsync()
        foreach ($line in @('5', '1', '1', $fixture, '1', '1', '0', '', '0')) {
            $process.StandardInput.WriteLine($line)
        }
        $process.StandardInput.Close()
        if (!$process.WaitForExit(12000)) {
            $process.Kill()
            throw 'The read-only interactive smoke timed out'
        }
        $output = $outputTask.GetAwaiter().GetResult()
        $errors = $errorTask.GetAwaiter().GetResult()
        if ($process.ExitCode -ne 0 -or $errors -or !$output.Contains("PC CLEANER UNIVERSAL $version") -or
            !$output.Contains($file) -or [IO.File]::ReadAllText($file) -cne 'read-only menu probe') {
            throw ("Menu smoke verification failed with exit {0}.`n{1}`n{2}" -f $process.ExitCode, $errors, $output)
        }
        Write-Output "PC Cleaner $version interactive read-only menu moved into the fixture subfolder and displayed the exact selected file path."
    } finally {
        $process.Dispose()
    }
} finally {
    [IO.File]::Delete($file)
    [IO.Directory]::Delete($nested)
    [IO.Directory]::Delete($fixture)
}
