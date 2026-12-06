@echo off
rem Starts the tray icon hidden (used from the Startup shortcut).
set "SCRIPT_DIR=%~dp0"
start "Claude Office Gateway Tray" /min powershell.exe -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "%SCRIPT_DIR%powershell\tray.ps1"
