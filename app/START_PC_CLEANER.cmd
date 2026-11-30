@echo off
setlocal EnableExtensions DisableDelayedExpansion
chcp 65001 >nul
set "PCCLEAN_POWERSHELL=%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe"
if exist "%SystemRoot%\Sysnative\WindowsPowerShell\v1.0\powershell.exe" set "PCCLEAN_POWERSHELL=%SystemRoot%\Sysnative\WindowsPowerShell\v1.0\powershell.exe"
"%PCCLEAN_POWERSHELL%" -NoLogo -NoProfile -STA -ExecutionPolicy Bypass -File "%~dp0PC_Cleaner.ps1" %*
if errorlevel 1 (
  echo.
  echo PC Cleaner could not start or finish the requested action.
  if "%~1"=="" pause
  exit /b 1
)
exit /b 0
