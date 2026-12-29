@echo off
setlocal EnableExtensions
rem start.bat: iOS on the POCO F4 (munch). Enter (or 1) boots it all in RAM, as before: fastboot boot of Mu-Silicium
rem and the loader, the system image uploaded, the kernel started. Nothing is flashed; a reboot brings Android back.
rem The other entries are optional: Android's DSU slot (Magisk root needed), logs, settings and identity reset.
rem The DSU entries are alioth's separate DSU scripts in one menu (xiongnemo/hakios-alioth 624d7d2, 9fa7025). Made by assemble.sh.
pushd "%~dp0" || ( echo Cannot open this folder. & pause & exit /b 1 )
if exist "%~dp0bin\fastboot.exe" set "PT=%~dp0bin"
set "RESULT=0"

:menu
echo.
echo  iOS 16.5 on the POCO F4 (munch)
echo.
echo    1  Boot iOS in RAM (default; nothing is written to the phone)
echo    2  Boot iOS with the system image from the phone's DSU (faster; data stays in RAM)
if exist "dsu-data-ready.txt" echo    3  Boot iOS from the DSU and keep its data on the phone (unencrypted)
echo    4  DSU: status
echo    5  DSU: install the system image (Magisk root, Android running; asks INSTALL)
echo    6  DSU: update it with this package's system image (asks UPDATE)
echo    7  DSU: remove it
echo    8  Fetch the phone's log (USB in the loader, or Wi-Fi while iOS runs)
echo    9  Settings (settings.txt)
echo   10  Reset local Apple ID identity (identity.json)
echo    0  Exit
echo.
set "PICK="
set /p "PICK=Choose [1]: "
if not defined PICK set "PICK=1"
if "%PICK%"=="1" goto ram
if "%PICK%"=="2" goto dsu
if "%PICK%"=="3" if exist "dsu-data-ready.txt" goto keep
if "%PICK%"=="4" goto status
if "%PICK%"=="5" goto install
if "%PICK%"=="6" goto update
if "%PICK%"=="7" goto remove
if "%PICK%"=="8" goto phonelog
if "%PICK%"=="9" goto settings
if "%PICK%"=="10" goto resetid
if "%PICK%"=="0" goto done
echo Not on the menu: %PICK%
goto menu

:sileo
rem a package built with Sileo has a second payload without it: which one, at each boot
set "BOOT_ARGS="
if not exist "run-payload-nojb.bin" exit /b 0
choice /C YN /N /M "Boot with Sileo (jailbreak prefix)? [Y/N]: "
if errorlevel 2 set "BOOT_ARGS=-NoJB"
exit /b 0

:ram
call :sileo
powershell.exe -STA -NoLogo -NoProfile -ExecutionPolicy Bypass -File ".\boot-ios.ps1" %BOOT_ARGS%
set "RESULT=%ERRORLEVEL%"
echo.
pause
goto menu

:dsu
call :sileo
powershell.exe -STA -NoLogo -NoProfile -ExecutionPolicy Bypass -File ".\boot-ios.ps1" -Dsu %BOOT_ARGS%
set "RESULT=%ERRORLEVEL%"
echo.
pause
goto menu

:keep
call :sileo
powershell.exe -STA -NoLogo -NoProfile -ExecutionPolicy Bypass -File ".\boot-ios.ps1" -Persist -Apply %BOOT_ARGS%
set "RESULT=%ERRORLEVEL%"
echo.
pause
goto menu

:status
powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File ".\dsu.ps1" status
echo.
pause
goto menu

:install
echo.
echo  The DSU puts this package's system image into Android's own "Dynamic System" files in /data.
echo  No partition is changed. Needs Magisk root, the phone in Android, and about 10 GiB free after it.
echo  Do not use Android's DSU Loader or the Dynamic System notification afterwards: that deletes it.
echo.
echo    1  System only (2 GiB dummy data; iOS data stays in RAM - Menu 2)
echo    2  System + 16 GiB iOS data (enables Menu 3 keep-data, unencrypted)
echo    3  System + 32 GiB iOS data (enables Menu 3 keep-data, unencrypted)
echo    4  System + 48 GiB iOS data (enables Menu 3 keep-data, unencrypted)
echo    0  Cancel
echo.
set "DSU_MODE="
set /p "DSU_MODE=Choose [2]: "
if not defined DSU_MODE set "DSU_MODE=2"
set "DSU_ARGS="
if "%DSU_MODE%"=="1" set "DSU_ARGS=-SystemOnly"
if "%DSU_MODE%"=="2" set "DSU_ARGS=-DataGiB 16"
if "%DSU_MODE%"=="3" set "DSU_ARGS=-DataGiB 32"
if "%DSU_MODE%"=="4" set "DSU_ARGS=-DataGiB 48"
if "%DSU_MODE%"=="0" goto menu
if not defined DSU_ARGS ( echo Not on the menu: %DSU_MODE% & pause & goto menu )
powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File ".\dsu.ps1" install %DSU_ARGS%
choice /C YN /N /M "Install it now? [Y/N]: "
if errorlevel 2 goto menu
powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File ".\dsu.ps1" install %DSU_ARGS% -Apply
echo.
pause
goto menu

:update
powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File ".\dsu.ps1" update -Apply
echo.
pause
goto menu

:remove
powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File ".\dsu.ps1" remove
choice /C YN /N /M "Remove the DSU (and any iOS data kept there)? [Y/N]: "
if errorlevel 2 goto menu
powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File ".\dsu.ps1" remove -Apply
echo.
pause
goto menu

:phonelog
powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File ".\get-log.ps1"
echo.
pause
goto menu

:settings
call "%~dp0settings.bat"
goto menu

:resetid
echo.
echo  This backs up the current private identity.json to identity.json.bak
echo  and generates a brand-new UUID and hardware key for the next boot.
choice /C YN /N /M "Reset local Apple ID identity now? [Y/N]: "
if errorlevel 2 goto menu
powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -Command ". '%~dp0apps-push.ps1'; Reset-KitIdentity -Root '%~dp0'"
echo.
pause
goto menu

:done
popd
exit /b %RESULT%
