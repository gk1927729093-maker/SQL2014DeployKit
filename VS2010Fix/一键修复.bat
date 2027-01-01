@echo off
title SQL Server 2014 VS2010 Fix Plugin (Auto)
echo One-click: apply bundled VS2010 SP1 patch...
if not exist "%~dp0VS2010Fix.ps1" (
  echo ERROR: VS2010Fix.ps1 not found next to this bat file.
  pause
  exit /b 1
)
choice /M "This action can change system settings or stop a stalled installer. Continue"
if errorlevel 2 exit /b 2
if not errorlevel 1 exit /b 2
"%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -ExecutionPolicy Bypass -File "%~dp0VS2010Fix.ps1" -Auto
set "result=%errorlevel%"
echo.
echo Exit code: %result%
pause
exit /b %result%
