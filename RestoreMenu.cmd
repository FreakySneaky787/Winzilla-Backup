@echo off
rem ============================================================
rem  RestoreMenu.cmd - starts automatically when booting from the boot stick
rem  (lives in boot.wim under X:\Windows\System32, started via winpeshl.ini)
rem ============================================================
setlocal EnableExtensions
title Winzilla Backup - Restore Menu

:menu
cls
echo ==============================================
echo    WINZILLA BACKUP  -  started from the boot stick
echo ==============================================
echo.
set "SRCROOT="
for %%D in (C D E F G H I J K L M N O P Q R S T U V W Y Z) do (
  if not defined SRCROOT if exist "%%D:\SystemBackup\image.esd" set "SRCROOT=%%D:"
  if not defined SRCROOT if exist "%%D:\SystemBackup\image.wim" set "SRCROOT=%%D:"
  if not defined SRCROOT if exist "%%D:\SystemBackup\image.swm" set "SRCROOT=%%D:"
)
set "BPC=?"
set "BDATE=?"
set "BLW=C:"
rem DATUM = backups made with the old German version
if defined SRCROOT if exist "%SRCROOT%\SystemBackup\info.txt" (
  for /f "usebackq tokens=1,* delims==" %%A in ("%SRCROOT%\SystemBackup\info.txt") do (
    if /i "%%A"=="PC" set "BPC=%%B"
    if /i "%%A"=="SYS" set "BLW=%%B:"
    if /i "%%A"=="DATE" set "BDATE=%%B"
    if /i "%%A"=="DATUM" set "BDATE=%%B"
    if /i "%%A"=="VOL" call :addlw "%%B"
  )
)
rem Make the date readable: 2026-12-03_1035 -> 2026-12-03 10:35
if not "%BDATE%"=="?" set "BDATE=%BDATE:~0,10% %BDATE:~11,2%:%BDATE:~13,2%"
if defined SRCROOT (
  echo   Backup found on %SRCROOT%
  echo     PC: %BPC%   Date: %BDATE%   Drives: %BLW%
) else (
  echo   NO backup found.
  echo   Connect the stick/disk with the backup, then choose 0.
)
echo.
echo   1  Restore the backup to THIS PC
echo      (the chosen disk is completely erased)
echo.
echo   2  Windows recovery (repair, system restore)
echo   3  Command prompt (for experts, back with  exit )
echo   4  Restart
echo   5  Shut down
echo   0  Search drives again (stick plugged in just now?)
echo.
set "C="
set /p "C=Choice: "
if "%C%"=="1" goto :restore
if "%C%"=="2" goto :recenv
if "%C%"=="3" goto :shell
if "%C%"=="4" goto :reboot
if "%C%"=="5" goto :shutdown
goto :menu

:restore
rem Prefer the Restore.cmd next to the backup, otherwise the one built into the boot image
set "RS=X:\Windows\System32\Restore.cmd"
if defined SRCROOT if exist "%SRCROOT%\Restore.cmd" set "RS=%SRCROOT%\Restore.cmd"
call "%RS%"
goto :menu

:recenv
if exist X:\sources\recovery\recenv.exe (X:\sources\recovery\recenv.exe) else (echo The Windows recovery is not available on this stick. & pause)
goto :menu

:shell
echo Type  exit  to go back to the menu.
cmd /k
goto :menu

:reboot
wpeutil reboot
goto :menu

:shutdown
wpeutil shutdown
goto :menu

:addlw
for /f "delims=;" %%V in ("%~1") do set "BLW=%BLW% %%V:"
goto :eof
