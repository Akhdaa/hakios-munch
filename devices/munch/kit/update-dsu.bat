@echo off
setlocal
powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File "%~dp0dsu.ps1" update %*
set "RESULT=%ERRORLEVEL%"
echo.
pause
exit /b %RESULT%
