@echo off
rem Shows the Google Tasks lists. Read only, changes nothing.
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0tasks-sync.ps1" lists
echo.
pause
