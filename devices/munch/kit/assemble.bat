@echo off
setlocal
rem Makes the bootable iOS package for a POCO F4 (munch) from this kit, in WSL (Windows Subsystem for Linux):
rem assemble.sh builds ios-munch beside this folder and populates its apps directory (see README.md).
rem Have the iOS 16.5 IPSW already? Drop it on this file, or drag it into the window when it asks.
where wsl > nul 2>&1
if errorlevel 1 goto nowsl
wsl -e true > nul 2>&1
if errorlevel 1 goto nodistro
set "KIT=%~dp0"
set "KIT=%KIT:~0,-1%"
for /f "usebackq delims=" %%p in (`wsl wslpath -a "%KIT%"`) do set "WKIT=%%p"
rem The iOS 16.5 IPSW dropped on this file (or given as its only argument): used instead of a download. The whole
rem argument line is taken, since the IPSW's name holds commas, which cmd would split it at.
set "DROPPED=%*"
if defined DROPPED set "DROPPED=%DROPPED:"=%"
if defined DROPPED if /i "%DROPPED:~-5%"==".ipsw" goto dropped
wsl bash "%WKIT%/assemble.sh" %*
set "RESULT=%ERRORLEVEL%"
goto finished

:dropped
if not exist "%DROPPED%" ( echo No such file: %DROPPED% & pause & exit /b 1 )
for /f "usebackq delims=" %%p in (`wsl wslpath -a "%DROPPED%"`) do set "WIPSW=%%p"
echo Using the IPSW %DROPPED%
wsl env "IPSW=%WIPSW%" bash "%WKIT%/assemble.sh"
set "RESULT=%ERRORLEVEL%"
:finished
echo.
pause
exit /b %RESULT%

:nowsl
echo WSL is needed: run "wsl --install" in an administrator PowerShell, restart, then run this file again.
pause
exit /b 1

:nodistro
echo WSL has no Linux yet: run "wsl --install -d Ubuntu", set up its user, then run this file again.
pause
exit /b 1
