@echo off
rem ---------------------------------------------------------------
rem  Portable Ventoy Multiboot Library - launcher
rem
rem  Everything is relative to this file (%~dp0), so the library
rem  works from any drive letter and after being copied to the
rem  Ventoy drive. No administrator rights are used and nothing
rem  outside this folder is read or written.
rem ---------------------------------------------------------------
setlocal
set "LIB=%~dp0"

if not exist "%LIB%Scripts\menu.ps1" goto :incomplete
if not exist "%LIB%Scripts\manifest.json" goto :incomplete

where powershell >nul 2>nul
if errorlevel 1 (
    echo.
    echo   Windows PowerShell was not found on this computer.
    echo   The library needs Windows PowerShell 5.1 or newer.
    echo.
    pause
    exit /b 1
)

pushd "%LIB%"
powershell -NoProfile -ExecutionPolicy Bypass -File "%LIB%Scripts\menu.ps1" %*
set "CODE=%ERRORLEVEL%"
popd

if not "%CODE%"=="0" (
    echo.
    echo   The download manager exited with code %CODE%.
    echo   Run this launcher again to resume; partial files are kept.
    echo.
    pause
)
endlocal & exit /b %CODE%

:incomplete
echo.
echo   This copy of the library is incomplete.
echo.
echo   Scripts\menu.ps1 or Scripts\manifest.json is not next to START.cmd.
echo   Copy the CONTENTS of the library folder to the ROOT of the drive,
echo   so that START.cmd, Scripts, ISO and ventoy sit side by side:
echo.
echo       E:\START.cmd
echo       E:\Scripts\menu.ps1
echo       E:\ISO\
echo       E:\ventoy\ventoy.json
echo.
if not exist "%LIB%Scripts" echo   Missing folder: %LIB%Scripts
if not exist "%LIB%ventoy" echo   Missing folder: %LIB%ventoy
pause
exit /b 1
