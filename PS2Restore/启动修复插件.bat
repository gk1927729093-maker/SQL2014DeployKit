@echo off
title PowerShell 2.0 Restore Plugin
echo Starting PowerShell 2.0 restore plugin...
if not exist "%~dp0PS2Restore.ps1" (
  echo ERROR: PS2Restore.ps1 not found next to this bat file.
  pause
  exit /b 1
)
"%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -ExecutionPolicy Bypass -File "%~dp0PS2Restore.ps1"
set "result=%errorlevel%"
echo.
echo Exit code: %result%
pause
exit /b %result%
