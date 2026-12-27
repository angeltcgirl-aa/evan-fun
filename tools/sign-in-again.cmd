@echo off
rem Signs in to Google Tasks again. Opens the browser.
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0tasks-sync.ps1" auth
echo.
pause
