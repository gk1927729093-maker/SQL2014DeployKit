@echo off
title SQL Server 2014 Fix Tool
echo Starting SQL Server 2014 repair tool...
if not exist "%~dp0SQL2014_FixTool.ps1" (
  echo ERROR: SQL2014_FixTool.ps1 not found next to this bat file.
  pause
  exit /b 1
)
if not exist "%~dp0ps2dlc\loadGAC.ps1" echo Source files only. For offline repairs, extract the Offline ZIP from GitHub Releases.
"%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -ExecutionPolicy Bypass -File "%~dp0SQL2014_FixTool.ps1"
set "result=%errorlevel%"
echo.
echo Exit code: %result%
pause
exit /b %result%
