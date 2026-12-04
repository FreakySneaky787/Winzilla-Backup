@echo off
rem ============================================================
rem  RestoreMenu.cmd - startet automatisch beim Booten vom Boot-Stick
rem  (liegt im boot.wim unter X:\Windows\System32, gestartet ueber winpeshl.ini)
rem ============================================================
setlocal EnableExtensions
title System-Restore Menue

:menu
cls
echo ==============================================
echo    SYSTEM-RESTORE  -  vom Boot-Stick gestartet
echo ==============================================
echo.
set "SRCROOT="
for %%D in (C D E F G H I J K L M N O P Q R S T U V W Y Z) do (
  if not defined SRCROOT if exist "%%D:\SystemBackup\image.esd" set "SRCROOT=%%D:"
  if not defined SRCROOT if exist "%%D:\SystemBackup\image.wim" set "SRCROOT=%%D:"
  if not defined SRCROOT if exist "%%D:\SystemBackup\image.swm" set "SRCROOT=%%D:"
)
set "BPC=?"
set "BDATUM=?"
set "BLW=C:"
if defined SRCROOT if exist "%SRCROOT%\SystemBackup\info.txt" (
  for /f "usebackq tokens=1,* delims==" %%A in ("%SRCROOT%\SystemBackup\info.txt") do (
    if /i "%%A"=="PC" set "BPC=%%B"
    if /i "%%A"=="DATUM" set "BDATUM=%%B"
    if /i "%%A"=="VOL" call :addlw "%%B"
  )
)
rem Datum lesbar machen: 2026-12-03_1035 -> 03.12.2026 10:35
if not "%BDATUM%"=="?" set "BDATUM=%BDATUM:~8,2%.%BDATUM:~5,2%.%BDATUM:~0,4% %BDATUM:~11,2%:%BDATUM:~13,2%"
if defined SRCROOT (
  echo   Backup gefunden auf %SRCROOT%
  echo     PC: %BPC%   Datum: %BDATUM%   Laufwerke: %BLW%
) else (
  echo   KEIN Backup gefunden.
  echo   Stick/Festplatte mit dem Backup anschliessen und dann 0 waehlen.
)
echo.
echo   1  Backup auf DIESEN PC zurueckspielen
echo      (die gewaehlte Festplatte wird dabei komplett geloescht)
echo.
echo   2  Windows-Wiederherstellung (Reparatur, Systemwiederherstellung)
echo   3  Eingabeaufforderung (fuer Profis, mit  exit  zurueck)
echo   4  Neu starten
echo   5  Ausschalten
echo   0  Laufwerke neu suchen (Stick erst jetzt eingesteckt?)
echo.
set "C="
set /p "C=Auswahl: "
if "%C%"=="1" goto :restore
if "%C%"=="2" goto :recenv
if "%C%"=="3" goto :shell
if "%C%"=="4" goto :reboot
if "%C%"=="5" goto :shutdown
goto :menu

:restore
rem Bevorzugt die Restore.cmd neben dem Backup, sonst die im Boot-Image eingebaute
set "RS=X:\Windows\System32\Restore.cmd"
if defined SRCROOT if exist "%SRCROOT%\Restore.cmd" set "RS=%SRCROOT%\Restore.cmd"
call "%RS%"
goto :menu

:recenv
if exist X:\sources\recovery\recenv.exe (X:\sources\recovery\recenv.exe) else (echo Die Windows-Wiederherstellung ist auf diesem Stick nicht vorhanden. & pause)
goto :menu

:shell
echo Mit  exit  geht es zurueck ins Menue.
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
