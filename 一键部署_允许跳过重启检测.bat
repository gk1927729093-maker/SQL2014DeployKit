@echo off
title SQL Server 2014 Deploy Tool (Skip Reboot Rule)
echo One-click deploy with reboot-rule skip...
if not exist "%~dp0SQL2014_FixTool.ps1" (
  echo ERROR: SQL2014_FixTool.ps1 not found next to this bat file.
  pause
  exit /b 1
)
echo Checking offline files before deployment...
"%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -ExecutionPolicy Bypass -File "%~dp0Verify-Components.ps1"
if errorlevel 1 (
  echo Offline files incomplete or invalid. Extract the Offline ZIP from GitHub Releases.
  pause
  exit /b 1
)
echo This tool can install prerequisites and change system settings.
echo Review the action list before confirming.
"%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -ExecutionPolicy Bypass -File "%~dp0SQL2014_FixTool.ps1" -Deploy -SkipRebootRule
set "result=%errorlevel%"
echo.
echo Exit code: %result%
pause
exit /b %result%
