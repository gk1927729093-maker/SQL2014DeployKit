@echo off
setlocal
title SQL2014 - Verify offline components
"%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -ExecutionPolicy Bypass -File "%~dp0Verify-Components.ps1"
set "result=%errorlevel%"
echo.
echo Exit code: %result%
pause
exit /b %result%
