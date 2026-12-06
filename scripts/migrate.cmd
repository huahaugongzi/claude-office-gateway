@echo off
rem Double-click to migrate the legacy nginx install to this project.
rem Asks for elevation (UAC); the transcript is written to dist\migrate.log.
setlocal
set "SCRIPT_DIR=%~dp0"
powershell.exe -NoProfile -ExecutionPolicy Bypass -Command "Start-Process powershell -Verb RunAs -ArgumentList '-NoProfile','-ExecutionPolicy','Bypass','-File','%SCRIPT_DIR%migrate-legacy.ps1'"
