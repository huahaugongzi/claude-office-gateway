@echo off
rem Claude Office Gateway - control CLI wrapper.
rem Usage: claude-office-gateway.cmd set-port 15443
setlocal
set "SCRIPT_DIR=%~dp0"
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%SCRIPT_DIR%powershell\claude-office-gateway.ps1" %*
exit /b %ERRORLEVEL%
