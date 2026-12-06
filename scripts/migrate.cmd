@echo off
rem Double-click (or run) to migrate the legacy nginx install to this project.
rem Asks for elevation via UAC; the log is written next to this file.
setlocal
set "SCRIPT_DIR=%~dp0"
set "LOG=%SCRIPT_DIR%..\dist\migrate.log"
if not exist "%SCRIPT_DIR%..\dist" mkdir "%SCRIPT_DIR%..\dist"
powershell.exe -NoProfile -ExecutionPolicy Bypass -Command ^
  "Start-Process powershell -Verb RunAs -ArgumentList '-NoProfile','-ExecutionPolicy','Bypass','-Command','& { & ''%SCRIPT_DIR%migrate-legacy.ps1'' *>&1 | Tee-Object -FilePath ''%LOG%''; Read-Host ''Press Enter to close'' }'"
