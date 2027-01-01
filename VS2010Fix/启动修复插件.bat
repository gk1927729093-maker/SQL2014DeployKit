@echo off
title SQL Server 2014 VS2010 Fix Plugin
echo Starting VS2010 instance fix plugin...
if not exist "%~dp0VS2010Fix.ps1" (
  echo ERROR: VS2010Fix.ps1 not found next to this bat file.
  pause
  exit /b 1
)
"%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -ExecutionPolicy Bypass -File "%~dp0VS2010Fix.ps1"
set "result=%errorlevel%"
echo.
echo Exit code: %result%
pause
exit /b %result%
