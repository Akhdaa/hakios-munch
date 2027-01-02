@echo off
setlocal
powershell.exe -STA -NoLogo -NoProfile -ExecutionPolicy Bypass -File "%~dp0install-ipa.ps1" %*
echo.
pause
