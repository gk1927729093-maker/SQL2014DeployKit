@echo off
title SQL Server 2014 VSTA Fix Plugin
echo Starting SQL Server 2014 install-hang fix plugin...
if not exist "%~dp0VSTAFix.ps1" (
  echo ERROR: VSTAFix.ps1 not found next to this bat file.
  pause
  exit /b 1
)
"%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -ExecutionPolicy Bypass -File "%~dp0VSTAFix.ps1"
set "result=%errorlevel%"
echo.
echo Exit code: %result%
pause
exit /b %result%
