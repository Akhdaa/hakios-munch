@echo off
setlocal
powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File "%~dp0boot-ios.ps1" -Persist %*
set "RESULT=%ERRORLEVEL%"
echo.
pause
exit /b %RESULT%
