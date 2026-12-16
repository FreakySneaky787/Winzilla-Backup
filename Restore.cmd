@echo off
rem ============================================================
rem  Restore.cmd - Writes the system backup back onto a disk
rem  Start: boot from the boot stick -> the menu appears by itself -> 1
rem         (or manually in a command prompt:  E:\Restore.cmd )
rem  WARNING: The chosen target disk is COMPLETELY erased!
rem  Note: the Windows recovery environment has no findstr/choice/
rem        powershell - so only simple cmd commands are used.
rem ============================================================
setlocal EnableExtensions
title Winzilla Backup - Restore
cls
echo =====================================
echo     WINZILLA BACKUP - RESTORE
echo =====================================
echo.

rem ---- 1) Find the backup ----
:findsrc
set "SRC="
set "MODE="
for %%D in (C D E F G H I J K L M N O P Q R S T U V W Y Z) do (
  if not defined SRC if exist "%%D:\SystemBackup\image.esd" (set "SRC=%%D:\SystemBackup" & set "SRCDRV=%%D" & set "MODE=esd")
  if not defined SRC if exist "%%D:\SystemBackup\image.wim" (set "SRC=%%D:\SystemBackup" & set "SRCDRV=%%D" & set "MODE=wim")
  if not defined SRC if exist "%%D:\SystemBackup\image.swm" (set "SRC=%%D:\SystemBackup" & set "SRCDRV=%%D" & set "MODE=swm")
  if not defined SRC if exist "%%D:\SystemBackup\previous_backup\image.*" (set "SRC=%%D:\SystemBackup" & set "SRCDRV=%%D")
)
if not defined SRC (
  echo ERROR: No backup found ^(\SystemBackup\image.esd, image.wim or image.swm^).
  echo Is the USB stick / external disk connected?
  goto :end
)
rem An aborted backup run leaves the complete previous backup in previous_backup
if not exist "%SRC%\previous_backup\image.*" goto :srcok
echo The last backup run on %SRCDRV%: was ABORTED - its image is incomplete.
echo The complete previous backup is still there (previous_backup).
set "PB="
set /p "PB=Put the previous backup back and use it? (y/n): "
if /i "%PB%"=="j" set "PB=y"
if /i not "%PB%"=="y" goto :end
del /q "%SRC%\image*.*" "%SRC%\data_*.*" >nul 2>&1
move /y "%SRC%\previous_backup\*.*" "%SRC%\" >nul
rd /s /q "%SRC%\previous_backup" >nul 2>&1
echo Previous backup restored.
goto :findsrc
:srcok
set "LOG=%SRC%\restore.log"
call :log "Backup found: %SRC% (type %MODE%)"

rem Driver folder: \Drivers (new) or \Treiber (old version of the tool)
set "DRVROOT="
if exist "%SRCDRV%:\Treiber\" set "DRVROOT=%SRCDRV%:\Treiber"
if exist "%SRCDRV%:\Drivers\" set "DRVROOT=%SRCDRV%:\Drivers"

rem Letters for the boot partition (preferably S:) and Windows (preferably W:) - only used during the restore.
rem If one is already taken (card reader, backup stick, stale entry), another free one is used.
set "HAVESUBST="
if exist "%SystemRoot%\System32\subst.exe" set "HAVESUBST=1"
set "PL="
call :tryletter S
if not defined PL for %%X in (P O N M L K J I H G) do if not defined PL call :tryletter %%X
set "ESPL=%PL%"
set "PL="
call :tryletter W
if not defined PL for %%X in (V U T Q P O N M L K J I H G) do if not defined PL call :tryletter %%X
set "WINL=%PL%"
if not defined ESPL goto :letterconflict
if not defined WINL goto :letterconflict

rem Space needed (written into info.txt by the backup script)
set "NEEDGB="
set "BPC=?"
set "BDATE=?"
if exist "%SRC%\info.txt" for /f "usebackq tokens=1,2 delims==" %%A in ("%SRC%\info.txt") do (
  if /i "%%A"=="NEEDGB" set "NEEDGB=%%B"
  if /i "%%A"=="PC" set "BPC=%%B"
  if /i "%%A"=="DATE" set "BDATE=%%B"
  if /i "%%A"=="DATUM" set "BDATE=%%B"
)

rem More backed-up drives (lines VOL=letter;label;GB needed;original GB;file)
set "EXN=0"
set "EXSEL=0"
set "EXTRANEED=0"
set "EXTRASIZE=0"
set "EXFAIL="
set "EXOK=0"
if exist "%SRC%\info.txt" for /f "usebackq tokens=1,* delims==" %%A in ("%SRC%\info.txt") do if /i "%%A"=="VOL" call :addvol "%%B"
if not "%EXN%"=="0" call :askvols
set "TOTALNEED="
if defined NEEDGB set /a TOTALNEED=NEEDGB+EXTRANEED

rem Which disk holds the backup? (it must never be the target)
set "SRCDISK="
(echo select volume %SRCDRV%& echo detail volume) > "%TEMP%\dp_vol.txt"
for /f "tokens=1-3" %%A in ('diskpart /s "%TEMP%\dp_vol.txt"') do if "%%A"=="*" set "SRCDISK=%%C"

rem ---- 2) Check UEFI ----
wpeutil UpdateBootInfo >nul 2>&1
set "FW="
for /f "tokens=3" %%A in ('reg query HKLM\System\CurrentControlSet\Control /v PEFirmwareType 2^>nul') do set "FW=%%A"
if "%FW%"=="0x2" goto :uefiok
rem Second test (if wpeutil is missing): does the current environment boot via .efi?
set "BP=none"
for /f "tokens=1,*" %%A in ('bcdedit /enum {current} 2^>nul') do if /i "%%A"=="path" set "BP=%%B"
if /i "%BP:~-4%"==".efi" goto :uefiok
echo WARNING: The PC does NOT seem to be started in UEFI mode.
echo This script only supports UEFI. Turn on UEFI boot in the BIOS/UEFI setup.
set "GOON="
set /p "GOON=Continue anyway? (y/n): "
if /i "%GOON%"=="y" goto :uefiok
if /i "%GOON%"=="j" goto :uefiok
goto :end
:uefiok

rem ---- 3) Drivers for THIS PC (before choosing the disk) ----
rem Loaded right away, so disks behind e.g. Intel RST/VMD show up in the list.
rem The same folder is added to the restored Windows later.
set "DRVDIR="
set "DRVRES=none added"
if defined DRVROOT call :pickdrv
if defined DRVDIR call :loadpe

rem ---- 4) Choose the target disk ----
:pickdisk
echo.
echo Disks:
echo list disk > "%TEMP%\dp_list.txt"
diskpart /s "%TEMP%\dp_list.txt"
echo.
if defined SRCDISK echo Disk %SRCDISK% is the stick / disk with the backup - do NOT choose it!
if defined TOTALNEED echo The target needs at least %TOTALNEED% GB.
echo Target disk not in the list? Then type  D  (loads disk drivers from the driver folder).
echo To cancel, type  X .
set "DISK="
set /p "DISK=Number of the TARGET disk: "
if /i "%DISK%"=="D" goto :loaddrivers
if /i "%DISK%"=="X" (echo Cancelled. & goto :end)
rem Digits only (without findstr - it is missing in the Windows recovery environment)
if not defined DISK (echo Invalid input - please type the disk number. & goto :pickdisk)
for /f "delims=0123456789" %%X in ("%DISK%") do (echo Invalid input - please type the disk number. & goto :pickdisk)
rem Remove leading zeros ("01" -> "1"), otherwise the backup disk lock could be bypassed
:stripzero
if not "%DISK%"=="0" if "%DISK:~0,1%"=="0" (set "DISK=%DISK:~1%" & goto :stripzero)

if "%DISK%"=="%SRCDISK%" (
  echo.
  echo ERROR: Disk %DISK% contains the backup itself and cannot be the target!
  goto :pickdisk
)

rem Find the size of the chosen disk (line with * = selected disk)
rem Example line:  * Disk 1    Online          476 GB      0 B        *
set "DSIZE="
set "DUNIT="
(echo select disk %DISK%& echo list disk) > "%TEMP%\dp_sel.txt"
for /f "tokens=1-6" %%A in ('diskpart /s "%TEMP%\dp_sel.txt"') do if "%%A"=="*" (set "DSIZE=%%E" & set "DUNIT=%%F")
if not defined DSIZE (
  echo ERROR: There is no disk %DISK%.
  goto :pickdisk
)
set "DISKGB="
if /i "%DUNIT%"=="GB" set "DISKGB=%DSIZE%"
if /i "%DUNIT%"=="TB" set /a DISKGB=DSIZE*1024
if /i "%DUNIT%"=="MB" set "DISKGB=0"
if /i "%DUNIT%"=="KB" set "DISKGB=0"
if not defined TOTALNEED goto :sizeok
if not defined DISKGB goto :sizeok
if %DISKGB% GEQ %TOTALNEED% goto :sizeok
echo.
echo ERROR: Disk %DISK% is too small ^(%DSIZE% %DUNIT%, at least %TOTALNEED% GB needed^).
goto :pickdisk
:sizeok

rem Size of the extra partitions: as in the original if the disk is big enough - otherwise only as big as needed
set "USEORIG=0"
set "EXTRAMB=0"
if "%EXSEL%"=="0" goto :sizesdone
set /a ORIGNEED=EXTRASIZE+1
if defined NEEDGB set /a ORIGNEED=NEEDGB+EXTRASIZE+1
if defined DISKGB if %DISKGB% GEQ %ORIGNEED% set "USEORIG=1"
for /l %%i in (1,1,%EXN%) do call :calcvol %%i
:sizesdone

(echo select disk %DISK%& echo detail disk) > "%TEMP%\dp_detail.txt"
diskpart /s "%TEMP%\dp_detail.txt"
echo.
echo !!! ALL DATA ON DISK %DISK% (%DSIZE% %DUNIT%) WILL BE ERASED !!!
set "OK="
set /p "OK=Type YES to continue: "
if /i not "%OK%"=="YES" (echo Cancelled. & goto :end)
rem The duration in the summary starts here (without the time for the questions)
call :now
set "T0=%NOWS%"

rem ---- 5) Partition (GPT/UEFI) ----
call :log "Partitioning disk %DISK% (%DSIZE% %DUNIT%), extra drives: %EXSEL% ..."
(
  echo select disk %DISK%
  echo clean
  echo convert gpt
  echo create partition efi size=260
  echo format quick fs=fat32 label="System"
  echo assign letter=%ESPL%
  echo create partition msr size=16
  echo create partition primary
  echo format quick fs=ntfs label="Windows"
  echo assign letter=%WINL%
) > "%TEMP%\dp_part.txt"
if not "%EXSEL%"=="0" call :partextras >> "%TEMP%\dp_part.txt"
echo exit>> "%TEMP%\dp_part.txt"
diskpart /s "%TEMP%\dp_part.txt" >> "%LOG%" 2>&1
if errorlevel 1 (call :log "ERROR while partitioning." & goto :end)
if not exist %WINL%:\ (call :log "ERROR: Drive %WINL%: was not created." & goto :end)

rem ---- 6) Restore the image ----
rem DISM's temporary files go to the new disk, not into the small RAM disk of the restore environment
set "SCR=%WINL%:\SB_Scratch"
md "%SCR%" >nul 2>&1
call :log "Restoring Windows to %WINL%:\ (takes a while) ..."
if "%MODE%"=="esd" (
  dism /Apply-Image /ImageFile:"%SRC%\image.esd" /Index:1 /ApplyDir:%WINL%:\ /ScratchDir:"%SCR%" /LogPath:"%SRC%\dism_restore.log"
) else if "%MODE%"=="wim" (
  dism /Apply-Image /ImageFile:"%SRC%\image.wim" /Index:1 /ApplyDir:%WINL%:\ /ScratchDir:"%SCR%" /LogPath:"%SRC%\dism_restore.log"
) else (
  dism /Apply-Image /ImageFile:"%SRC%\image.swm" /SWMFile:"%SRC%\image*.swm" /Index:1 /ApplyDir:%WINL%:\ /ScratchDir:"%SCR%" /LogPath:"%SRC%\dism_restore.log"
)
if errorlevel 1 (call :log "ERROR: DISM apply failed. See %SRC%\dism_restore.log" & goto :end)

rem ---- 6b) Restore the extra drives ----
if not "%EXSEL%"=="0" for /l %%i in (1,1,%EXN%) do call :applyvol %%i

rem ---- 7) Compatibility with other hardware ----
call :log "Compatibility: enabling disk drivers at startup ..."
call :bootfix "%WINL%:\Windows\System32\config\SYSTEM"
if defined DRVDIR (
  call :log "Adding drivers from %DRVDIR% ..."
  set "DRVRES=added from %DRVDIR%"
  dism /Image:%WINL%:\ /Add-Driver /Driver:"%DRVDIR%" /Recurse /ScratchDir:"%SCR%" /LogPath:"%SRC%\dism_drivers.log" >> "%LOG%" 2>&1
  if errorlevel 1 (
    set "DRVRES=added from %DRVDIR%, some did not fit (dism_drivers.log)"
    call :log "WARNING: Not all drivers fit (see dism_drivers.log) - the restore continues."
  )
) else (
  call :log "No extra drivers added."
)

rd /s /q "%SCR%" >nul 2>&1

rem ---- 8) Make it bootable ----
call :log "Creating boot entries ..."
bcdboot %WINL%:\Windows /s %ESPL%: /f UEFI >> "%LOG%" 2>&1
if errorlevel 1 (call :log "ERROR: bcdboot failed." & goto :end)

call :log "=== RESTORE FINISHED ==="
call :summary
echo.
echo Done! After Windows has started on this PC:
echo   connect the stick, run Start-Backup.bat from \Backup-Script
echo   and choose option 7 "Finish the move" (activation, PC name, drivers).
echo.
echo Unplug the USB stick and press a key to restart.
pause >nul
wpeutil reboot 2>nul || exit
goto :eof

rem ------------------------------------------------------------
:bootfix
rem Sets Windows' own disk drivers (AHCI, NVMe, Intel RST/VMD) to "load at boot".
rem Usually prevents INACCESSIBLE_BOOT_DEVICE on other hardware.
reg load HKLM\SB_SYS "%~1" >nul 2>&1
if errorlevel 1 (call :log "WARNING: Registry of the new system cannot be loaded - step skipped." & goto :eof)
set "CSN=1"
for /f "tokens=3" %%A in ('reg query HKLM\SB_SYS\Select /v Current 2^>nul') do set /a CSN=%%A
set "CSK=HKLM\SB_SYS\ControlSet00%CSN%\Services"
for %%S in (storahci stornvme iaStorAVC iaStorVD iaStorAC iaStorV) do (
  reg query "%CSK%\%%S" >nul 2>&1 && (
    reg add "%CSK%\%%S" /v Start /t REG_DWORD /d 0 /f >nul 2>&1
    reg delete "%CSK%\%%S\StartOverride" /f >nul 2>&1
    call :log "  %%S: loaded at startup"
  )
)
rem Release the old drive letters of the extra drives so Windows gives them to the new partitions
if not "%EXSEL%"=="0" for /l %%i in (1,1,%EXN%) do call :freeletter %%i
reg unload HKLM\SB_SYS >nul 2>&1
goto :eof

:addvol
for /f "tokens=1-5 delims=;" %%a in ("%~1") do call :addvol2 "%%a" "%%b" "%%c" "%%d" "%%e"
goto :eof

:addvol2
set /a EXN+=1
set "EX%EXN%_L=%~1"
set "EX%EXN%_LBL=%~2"
set "EX%EXN%_NEED=%~3"
set "EX%EXN%_SIZE=%~4"
set "EX%EXN%_BASE=%~5"
set "EX%EXN%_SEL=0"
goto :eof

:askvols
echo.
echo Besides Windows, the backup contains more drives.
echo They are written to the target disk as separate partitions.
for /l %%i in (1,1,%EXN%) do call :askvol %%i
goto :eof

:askvol
call set "L=%%EX%1_L%%"
call set "LB=%%EX%1_LBL%%"
call set "ND=%%EX%1_NEED%%"
call set "SZ=%%EX%1_SIZE%%"
set "A="
set /p "A=  Restore drive %L%: too? [%LB%, needs about %ND% GB, was %SZ% GB] (y/n): "
if /i "%A%"=="y" goto :askvolyes
if /i "%A%"=="j" goto :askvolyes
goto :eof
:askvolyes
set "EX%1_SEL=1"
set /a EXSEL+=1
set /a EXTRANEED+=ND
set /a EXTRASIZE+=SZ
goto :eof

:calcvol
call set "S1=%%EX%1_SEL%%"
if not "%S1%"=="1" goto :eof
if "%USEORIG%"=="1" (call set "G=%%EX%1_SIZE%%") else (call set "G=%%EX%1_NEED%%")
set /a EX%1_MB=G*1024
set /a EXTRAMB+=G*1024
call :pickletter %1
goto :eof

:pickletter
rem Find a free letter for the new partition (only during the restore)
set "PL="
for %%X in (R Q P O N M L K J I H G) do if not defined PL call :tryletter %%X
set "EX%1_TL=%PL%"
goto :eof

:tryletter
if defined USED_%1 goto :eof
if /i "%1"=="%SRCDRV%" goto :eof
if exist %1:\ goto :eof
rem subst only works if the letter is really free (also detects stale entries)
if defined HAVESUBST (
  subst %1: "%TEMP%" <nul >nul 2>&1 || goto :eof
  subst %1: /d <nul >nul 2>&1
)
set "PL=%1"
set "USED_%1=1"
goto :eof

:partextras
rem Shrink the Windows partition and create the extra partitions behind it
echo shrink desired=%EXTRAMB% minimum=%EXTRAMB%
set "EXLEFT=%EXSEL%"
for /l %%i in (1,1,%EXN%) do call :partone %%i
goto :eof

:partone
call set "S1=%%EX%1_SEL%%"
if not "%S1%"=="1" goto :eof
call set "MB=%%EX%1_MB%%"
call set "LB=%%EX%1_LBL%%"
call set "TL=%%EX%1_TL%%"
set /a EXLEFT-=1
if "%EXLEFT%"=="0" (echo create partition primary) else (echo create partition primary size=%MB%)
echo format quick fs=ntfs label="%LB%"
if defined TL echo assign letter=%TL% noerr
goto :eof

:applyvol
call set "S1=%%EX%1_SEL%%"
if not "%S1%"=="1" goto :eof
call set "L=%%EX%1_L%%"
call set "B=%%EX%1_BASE%%"
call set "TL=%%EX%1_TL%%"
if not defined TL (call :log "ERROR: No free letter for drive %L%: - skipped." & set "EXFAIL=1" & goto :eof)
if not exist %TL%:\ (call :log "ERROR: Partition for drive %L%: is missing - skipped." & set "EXFAIL=1" & goto :eof)
call :log "Restoring drive %L%: (partition %TL%:) ..."
set "XF="
set "XM="
if exist "%SRC%\%B%.swm" (set "XF=%SRC%\%B%.swm" & set "XM=swm")
if exist "%SRC%\%B%.wim" (set "XF=%SRC%\%B%.wim" & set "XM=wim")
if exist "%SRC%\%B%.esd" (set "XF=%SRC%\%B%.esd" & set "XM=esd")
if not defined XF (call :log "ERROR: Image %B% is missing in the backup." & set "EXFAIL=1" & goto :eof)
if "%XM%"=="swm" (
  dism /Apply-Image /ImageFile:"%XF%" /SWMFile:"%SRC%\%B%*.swm" /Index:1 /ApplyDir:%TL%:\ /ScratchDir:"%SCR%" /LogPath:"%SRC%\dism_restore_%L%.log"
) else (
  dism /Apply-Image /ImageFile:"%XF%" /Index:1 /ApplyDir:%TL%:\ /ScratchDir:"%SCR%" /LogPath:"%SRC%\dism_restore_%L%.log"
)
if errorlevel 1 (call :log "WARNING: Drive %L%: was not restored completely - see dism_restore_%L%.log" & set "EXFAIL=1" & goto :eof)
call :log "  Drive %L%: done."
set /a EXOK+=1
goto :eof

:freeletter
call set "S1=%%EX%1_SEL%%"
if not "%S1%"=="1" goto :eof
call set "L=%%EX%1_L%%"
reg delete HKLM\SB_SYS\MountedDevices /v "\DosDevices\%L%:" /f >nul 2>&1 && call :log "  Letter %L%: released (the restored drive gets it)"
goto :eof

:pickdrv
rem Choose the driver folder (otherwise the PC would get the drivers of all earlier devices)
set "DRVDIR="
echo.
echo Drivers found on the stick. Choose the ones for THIS PC - they are loaded now
echo (so the disk shows up) and added to the restored Windows.
echo Driver folders in %DRVROOT% :
set "N=0"
for /d %%F in ("%DRVROOT%\*") do call :adddrv "%%F"
if "%N%"=="0" goto :pickdrvone
echo   0 = add no drivers
if not "%N%"=="1" echo   A = all
set "DSEL="
set /p "DSEL=Which drivers match THIS target PC? Number: "
if /i "%DSEL%"=="A" if not "%N%"=="1" (set "DRVDIR=%DRVROOT%" & goto :eof)
if not defined DSEL goto :eof
for /f "delims=0123456789" %%X in ("%DSEL%") do goto :eof
if "%DSEL%"=="0" goto :eof
if %DSEL% GTR %N% goto :eof
call set "DRVDIR=%%DRV%DSEL%%%"
goto :eof

:pickdrvone
set "A="
set /p "A=Use the drivers in %DRVROOT% for THIS PC? (y/n): "
if /i "%A%"=="y" set "DRVDIR=%DRVROOT%"
if /i "%A%"=="j" set "DRVDIR=%DRVROOT%"
goto :eof

:loadpe
rem Loads ONLY the disk controller drivers (class SCSIAdapter / HDC) into the running restore
rem environment, so the disk shows up. It runs in RAM with very little space: loading all
rem drivers (graphics etc., often several GB) fills it up and DISM then fails with
rem "not enough space" (0x80070070). All drivers are added to the restored Windows later.
call :log "Loading disk drivers from %DRVDIR% ..."
set "NL=0"
for /r "%DRVDIR%" %%I in (*.inf) do call :loadinf "%%I"
call :log "  %NL% disk driver(s) loaded - the other drivers are added to Windows later."
goto :eof

:loadinf
rem Class of the driver from the .inf ("type" also reads Unicode .inf files).
rem Disk drivers are small - big .inf files (graphics, audio: several MB) are skipped, reading them takes long.
set "IC="
if %~z1 GTR 1000000 goto :eof
for /f "tokens=1,2 delims==	 " %%a in ('type "%~1" 2^>nul') do if /i "%%a"=="Class" if not defined IC set "IC=%%~b"
if /i "%IC%"=="SCSIAdapter" goto :loadinf2
if /i "%IC%"=="HDC" goto :loadinf2
goto :eof
:loadinf2
drvload "%~1" >nul 2>&1 && set /a NL+=1
goto :eof

:adddrv
set /a N+=1
set "DRV%N%=%~1"
echo   %N% = %~nx1
goto :eof

:loaddrivers
if not defined DRVROOT (
  echo There is no folder %SRCDRV%:\Drivers. Save the drivers there first with the backup tool ^(option 6^).
  goto :pickdisk
)
call :pickdrv
if defined DRVDIR call :loadpe
goto :pickdisk

:now
rem Current time in seconds since midnight -> NOWS
set "TT=%time: =0%"
set /a NOWS=(1%TT:~0,2%-100)*3600+(1%TT:~3,2%-100)*60+(1%TT:~6,2%-100)
goto :eof

:summary
call :now
set /a DUR=NOWS-T0
if %DUR% LSS 0 set /a DUR+=86400
set /a DURH=DUR/3600
set /a DURM=DUR%%3600/60
set "DURM=0%DURM%"
set "DURM=%DURM:~-2%"
if not "%BDATE%"=="?" set "BDATE=%BDATE:~0,10% %BDATE:~11,2%:%BDATE:~13,2%"
set "EXTXT=none"
if not "%EXSEL%"=="0" set "EXTXT=%EXOK% of %EXSEL% restored"
call :log "-------------------- SUMMARY --------------------"
call :log "  Backup:       PC %BPC%, from %BDATE% (%MODE%)"
call :log "  Target disk:  %DISK% (%DSIZE% %DUNIT%)"
call :log "  Windows:      restored, boot entries created"
call :log "  Extra drives: %EXTXT%"
call :log "  Drivers:      %DRVRES%"
call :log "  Duration:     %DURH%:%DURM% h"
call :log "-------------------------------------------------"
if defined EXFAIL echo WARNING: At least one extra drive was not restored completely - see restore.log.
goto :eof

:letterconflict
echo ERROR: No free drive letter found for the new system.
echo Solution: unplug other USB devices and restart.
goto :end

:log
echo %~1
echo %date% %time%  %~1>> "%LOG%"
goto :eof

:end
echo.
pause
