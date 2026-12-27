@echo off
rem Two-way sync: phone changes come in first, then TASKS.md goes out.
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0tasks-sync.ps1" pull
if errorlevel 1 goto failed
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0tasks-sync.ps1" push
if errorlevel 1 goto failed
echo.
echo All synced.
pause
exit /b 0
:failed
echo.
echo Something went wrong, so the sync stopped. Try sign-in-again, or show this to Evan.
pause
exit /b 1
