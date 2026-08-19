@echo off
chcp 65001 >nul
setlocal
cd /d "%~dp0"
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0dsh-dev.ps1" restart
set "RC=%ERRORLEVEL%"
echo.
echo [exit code: %RC%]
pause
exit /b %RC%
