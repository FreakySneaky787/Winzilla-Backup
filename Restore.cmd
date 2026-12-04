@echo off
rem ============================================================
rem  Restore.cmd - Spielt das System-Backup auf eine Festplatte zurueck
rem  Start: Vom Boot-Stick booten -> Menue erscheint automatisch -> 1
rem         (oder manuell in einer Eingabeaufforderung:  E:\Restore.cmd )
rem  ACHTUNG: Die gewaehlte Ziel-Festplatte wird KOMPLETT geloescht!
rem  Hinweis: In der Windows-Wiederherstellung gibt es kein findstr/choice/
rem           powershell - darum nur einfache cmd-Befehle verwenden.
rem ============================================================
setlocal EnableExtensions
title System-Restore
cls
echo =====================================
echo        SYSTEM-RESTORE (einfach)
echo =====================================
echo.

rem ---- 1) Backup suchen ----
set "SRC="
set "MODE="
for %%D in (C D E F G H I J K L M N O P Q R S T U V W Y Z) do (
  if not defined SRC if exist "%%D:\SystemBackup\image.esd" (set "SRC=%%D:\SystemBackup" & set "SRCDRV=%%D" & set "MODE=esd")
  if not defined SRC if exist "%%D:\SystemBackup\image.wim" (set "SRC=%%D:\SystemBackup" & set "SRCDRV=%%D" & set "MODE=wim")
  if not defined SRC if exist "%%D:\SystemBackup\image.swm" (set "SRC=%%D:\SystemBackup" & set "SRCDRV=%%D" & set "MODE=swm")
)
if not defined SRC (
  echo FEHLER: Kein Backup gefunden ^(\SystemBackup\image.esd, image.wim oder image.swm^).
  echo Ist der USB-Stick / die externe Festplatte angeschlossen?
  goto :ende
)
set "LOG=%SRC%\restore.log"
call :log "Backup gefunden: %SRC% (Typ %MODE%)"

rem Buchstaben fuer Boot-Partition (bevorzugt S:) und Windows (bevorzugt W:) - gelten nur waehrend des Restores.
rem Ist einer schon belegt (Kartenleser, Backup-Stick, verwaister Eintrag), wird ein anderer freier genommen.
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

rem Benoetigter Platz (schreibt das Backup-Script in info.txt)
set "NEEDGB="
if exist "%SRC%\info.txt" for /f "usebackq tokens=1,2 delims==" %%A in ("%SRC%\info.txt") do if /i "%%A"=="NEEDGB" set "NEEDGB=%%B"

rem Weitere gesicherte Laufwerke (Zeilen VOL=Buchstabe;Name;GB gebraucht;GB Originalgroesse;Datei)
set "EXN=0"
set "EXSEL=0"
set "EXTRANEED=0"
set "EXTRASIZE=0"
set "EXFAIL="
if exist "%SRC%\info.txt" for /f "usebackq tokens=1,* delims==" %%A in ("%SRC%\info.txt") do if /i "%%A"=="VOL" call :addvol "%%B"
if not "%EXN%"=="0" call :askvols
set "TOTALNEED="
if defined NEEDGB set /a TOTALNEED=NEEDGB+EXTRANEED

rem Auf welcher Disk liegt das Backup? (diese darf nie Ziel sein)
set "SRCDISK="
(echo select volume %SRCDRV%& echo detail volume) > "%TEMP%\dp_vol.txt"
for /f "tokens=1-3" %%A in ('diskpart /s "%TEMP%\dp_vol.txt"') do if "%%A"=="*" set "SRCDISK=%%C"

rem ---- 2) UEFI pruefen ----
wpeutil UpdateBootInfo >nul 2>&1
set "FW="
for /f "tokens=3" %%A in ('reg query HKLM\System\CurrentControlSet\Control /v PEFirmwareType 2^>nul') do set "FW=%%A"
if "%FW%"=="0x2" goto :uefiok
rem Zweiter Test (falls wpeutil fehlt): bootet die aktuelle Umgebung ueber .efi?
set "BP=none"
for /f "tokens=1,*" %%A in ('bcdedit /enum {current} 2^>nul') do if /i "%%A"=="path" set "BP=%%B"
if /i "%BP:~-4%"==".efi" goto :uefiok
echo WARNUNG: Der PC scheint NICHT im UEFI-Modus gestartet zu sein.
echo Dieses Script unterstuetzt nur UEFI. Im BIOS/UEFI-Setup UEFI-Boot aktivieren.
set "GOON="
set /p "GOON=Trotzdem weiter? (j/n): "
if /i not "%GOON%"=="j" goto :ende
:uefiok

rem ---- 3) Ziel-Festplatte waehlen ----
:pickdisk
echo.
echo Vorhandene Festplatten:
echo list disk > "%TEMP%\dp_list.txt"
diskpart /s "%TEMP%\dp_list.txt"
echo.
if defined SRCDISK echo Disk %SRCDISK% ist der Stick / die Festplatte mit dem Backup - NICHT waehlen!
if defined TOTALNEED echo Das Ziel braucht mindestens %TOTALNEED% GB.
echo Ziel-Festplatte fehlt in der Liste? Dann  T  eingeben (laedt Treiber aus \Treiber).
set "DISK="
set /p "DISK=Nummer der ZIEL-Festplatte: "
if /i "%DISK%"=="T" goto :loaddrivers
rem Nur Ziffern erlaubt (ohne findstr - das fehlt in der Windows-Wiederherstellung)
if not defined DISK (echo Ungueltige Eingabe. & goto :ende)
for /f "delims=0123456789" %%X in ("%DISK%") do (echo Ungueltige Eingabe. & goto :ende)
rem Fuehrende Nullen weg ("01" -> "1"), sonst koennte die Backup-Disk-Sperre umgangen werden
:stripzero
if not "%DISK%"=="0" if "%DISK:~0,1%"=="0" (set "DISK=%DISK:~1%" & goto :stripzero)

if "%DISK%"=="%SRCDISK%" (
  echo.
  echo FEHLER: Disk %DISK% enthaelt das Backup selbst und kann nicht das Ziel sein!
  goto :pickdisk
)

rem Groesse der gewaehlten Disk ermitteln (Zeile mit * = ausgewaehlte Disk)
rem Beispielzeile:  * Datentraeger 1    Online          476 GB      0 B        *
set "DSIZE="
set "DUNIT="
(echo select disk %DISK%& echo list disk) > "%TEMP%\dp_sel.txt"
for /f "tokens=1-6" %%A in ('diskpart /s "%TEMP%\dp_sel.txt"') do if "%%A"=="*" (set "DSIZE=%%E" & set "DUNIT=%%F")
if not defined DSIZE (
  echo FEHLER: Disk %DISK% gibt es nicht.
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
echo FEHLER: Disk %DISK% ist zu klein ^(%DSIZE% %DUNIT%, gebraucht werden mind. %TOTALNEED% GB^).
goto :pickdisk
:sizeok

rem Groesse der Zusatz-Partitionen: wie im Original, wenn die Disk gross genug ist - sonst nur so gross wie noetig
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
echo !!! ALLE DATEN AUF DISK %DISK% (%DSIZE% %DUNIT%) WERDEN GELOESCHT !!!
set "OK="
set /p "OK=Zum Fortfahren JA eintippen: "
if /i not "%OK%"=="JA" (echo Abgebrochen. & goto :ende)

rem ---- 4) Partitionieren (GPT/UEFI) ----
call :log "Partitioniere Disk %DISK% (%DSIZE% %DUNIT%), weitere Laufwerke: %EXSEL% ..."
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
if errorlevel 1 (call :log "FEHLER beim Partitionieren." & goto :ende)
if not exist %WINL%:\ (call :log "FEHLER: Laufwerk %WINL%: wurde nicht erstellt." & goto :ende)

rem ---- 5) Image zurueckspielen ----
call :log "Spiele Windows auf %WINL%:\ zurueck (dauert eine Weile) ..."
if "%MODE%"=="esd" (
  dism /Apply-Image /ImageFile:"%SRC%\image.esd" /Index:1 /ApplyDir:%WINL%:\ /LogPath:"%SRC%\dism_restore.log"
) else if "%MODE%"=="wim" (
  dism /Apply-Image /ImageFile:"%SRC%\image.wim" /Index:1 /ApplyDir:%WINL%:\ /LogPath:"%SRC%\dism_restore.log"
) else (
  dism /Apply-Image /ImageFile:"%SRC%\image.swm" /SWMFile:"%SRC%\image*.swm" /Index:1 /ApplyDir:%WINL%:\ /LogPath:"%SRC%\dism_restore.log"
)
if errorlevel 1 (call :log "FEHLER: DISM Apply fehlgeschlagen. Siehe %SRC%\dism_restore.log" & goto :ende)

rem ---- 5b) Weitere Laufwerke zurueckspielen ----
if not "%EXSEL%"=="0" for /l %%i in (1,1,%EXN%) do call :applyvol %%i

rem ---- 6) Kompatibilitaet mit anderer Hardware ----
call :log "Kompatibilitaet: Festplatten-Treiber beim Start aktivieren ..."
call :bootfix "%WINL%:\Windows\System32\config\SYSTEM"
set "DRVDIR="
if exist "%SRCDRV%:\Treiber\" call :pickdrv
if defined DRVDIR (
  call :log "Fuege Treiber aus %DRVDIR% ein ..."
  dism /Image:%WINL%:\ /Add-Driver /Driver:"%DRVDIR%" /Recurse /LogPath:"%SRC%\dism_treiber.log" >> "%LOG%" 2>&1
  if errorlevel 1 call :log "WARNUNG: Nicht alle Treiber passten ^(siehe dism_treiber.log^) - Restore laeuft weiter."
) else (
  call :log "Keine Zusatz-Treiber eingebaut."
)

rem ---- 7) Bootfaehig machen ----
call :log "Erstelle Boot-Eintraege ..."
bcdboot %WINL%:\Windows /s %ESPL%: /f UEFI >> "%LOG%" 2>&1
if errorlevel 1 (call :log "FEHLER: bcdboot fehlgeschlagen." & goto :ende)

call :log "=== RESTORE FERTIG ==="
if defined EXFAIL echo ACHTUNG: Mindestens ein weiteres Laufwerk wurde nicht vollstaendig zurueckgespielt - siehe restore.log.
echo.
echo Fertig! USB-Stick abziehen und eine Taste druecken zum Neustart.
pause >nul
wpeutil reboot 2>nul || exit
goto :eof

rem ------------------------------------------------------------
:bootfix
rem Schaltet die Windows-eigenen Festplatten-Treiber (AHCI, NVMe, Intel RST/VMD)
rem auf "beim Booten laden". Verhindert meist INACCESSIBLE_BOOT_DEVICE auf anderer Hardware.
reg load HKLM\SB_SYS "%~1" >nul 2>&1
if errorlevel 1 (call :log "WARNUNG: Registry des neuen Systems nicht ladbar - Schritt uebersprungen." & goto :eof)
set "CSN=1"
for /f "tokens=3" %%A in ('reg query HKLM\SB_SYS\Select /v Current 2^>nul') do set /a CSN=%%A
set "CSK=HKLM\SB_SYS\ControlSet00%CSN%\Services"
for %%S in (storahci stornvme iaStorAVC iaStorVD iaStorAC iaStorV) do (
  reg query "%CSK%\%%S" >nul 2>&1 && (
    reg add "%CSK%\%%S" /v Start /t REG_DWORD /d 0 /f >nul 2>&1
    reg delete "%CSK%\%%S\StartOverride" /f >nul 2>&1
    call :log "  %%S: wird beim Start geladen"
  )
)
rem Alte Laufwerksbuchstaben der Zusatz-Laufwerke freigeben, damit Windows sie den neuen Partitionen gibt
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
echo Im Backup sind ausser Windows noch weitere Laufwerke.
echo Sie werden als eigene Partitionen auf die Ziel-Festplatte gespielt.
for /l %%i in (1,1,%EXN%) do call :askvol %%i
goto :eof

:askvol
call set "L=%%EX%1_L%%"
call set "LB=%%EX%1_LBL%%"
call set "ND=%%EX%1_NEED%%"
call set "SZ=%%EX%1_SIZE%%"
set "A="
set /p "A=  Laufwerk %L%: [%LB%, braucht ca. %ND% GB, war %SZ% GB] auch zurueckspielen? (j/n): "
if /i not "%A%"=="j" goto :eof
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
rem Freien Buchstaben fuer die neue Partition suchen (nur waehrend des Restores)
set "PL="
for %%X in (R Q P O N M L K J I H G) do if not defined PL call :tryletter %%X
set "EX%1_TL=%PL%"
goto :eof

:tryletter
if defined USED_%1 goto :eof
if /i "%1"=="%SRCDRV%" goto :eof
if exist %1:\ goto :eof
rem subst klappt nur, wenn der Buchstabe wirklich frei ist (erkennt auch verwaiste Eintraege)
if defined HAVESUBST (
  subst %1: "%TEMP%" <nul >nul 2>&1 || goto :eof
  subst %1: /d <nul >nul 2>&1
)
set "PL=%1"
set "USED_%1=1"
goto :eof

:partextras
rem Windows-Partition verkleinern und dahinter die Zusatz-Partitionen anlegen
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
if not defined TL (call :log "FEHLER: Kein freier Buchstabe fuer Laufwerk %L%: - uebersprungen." & set "EXFAIL=1" & goto :eof)
if not exist %TL%:\ (call :log "FEHLER: Partition fuer Laufwerk %L%: fehlt - uebersprungen." & set "EXFAIL=1" & goto :eof)
call :log "Spiele Laufwerk %L%: zurueck (Partition %TL%:) ..."
set "XF="
set "XM="
if exist "%SRC%\%B%.swm" (set "XF=%SRC%\%B%.swm" & set "XM=swm")
if exist "%SRC%\%B%.wim" (set "XF=%SRC%\%B%.wim" & set "XM=wim")
if exist "%SRC%\%B%.esd" (set "XF=%SRC%\%B%.esd" & set "XM=esd")
if not defined XF (call :log "FEHLER: Image %B% fehlt im Backup." & set "EXFAIL=1" & goto :eof)
if "%XM%"=="swm" (
  dism /Apply-Image /ImageFile:"%XF%" /SWMFile:"%SRC%\%B%*.swm" /Index:1 /ApplyDir:%TL%:\ /LogPath:"%SRC%\dism_restore_%L%.log"
) else (
  dism /Apply-Image /ImageFile:"%XF%" /Index:1 /ApplyDir:%TL%:\ /LogPath:"%SRC%\dism_restore_%L%.log"
)
if errorlevel 1 (call :log "WARNUNG: Laufwerk %L%: nicht vollstaendig zurueckgespielt - siehe dism_restore_%L%.log" & set "EXFAIL=1" & goto :eof)
call :log "  Laufwerk %L%: fertig."
goto :eof

:freeletter
call set "S1=%%EX%1_SEL%%"
if not "%S1%"=="1" goto :eof
call set "L=%%EX%1_L%%"
reg delete HKLM\SB_SYS\MountedDevices /v "\DosDevices\%L%:" /f >nul 2>&1 && call :log "  Buchstabe %L%: freigegeben (bekommt das zurueckgespielte Laufwerk)"
goto :eof

:pickdrv
rem Treiber-Ordner waehlen (sonst bekaeme der PC die Treiber aller frueheren Geraete)
echo.
echo Treiber-Ordner auf %SRCDRV%:\Treiber :
set "N=0"
for /d %%F in ("%SRCDRV%:\Treiber\*") do call :adddrv "%%F"
if "%N%"=="0" (set "DRVDIR=%SRCDRV%:\Treiber" & goto :eof)
echo   0 = keinen Treiber einbauen
if not "%N%"=="1" echo   A = alle
set "DSEL="
set /p "DSEL=Welche Treiber zu DIESEM Ziel-PC passen? Nummer: "
if /i "%DSEL%"=="A" if not "%N%"=="1" (set "DRVDIR=%SRCDRV%:\Treiber" & goto :eof)
if not defined DSEL goto :eof
for /f "delims=0123456789" %%X in ("%DSEL%") do goto :eof
if "%DSEL%"=="0" goto :eof
if %DSEL% GTR %N% goto :eof
call set "DRVDIR=%%DRV%DSEL%%%"
goto :eof

:adddrv
set /a N+=1
set "DRV%N%=%~1"
echo   %N% = %~nx1
goto :eof

:loaddrivers
if not exist "%SRCDRV%:\Treiber\" (
  echo Kein Ordner %SRCDRV%:\Treiber vorhanden. Treiber vorher mit dem Backup-Tool ^(Menue 4^) dort speichern.
  goto :pickdisk
)
echo Lade Treiber aus %SRCDRV%:\Treiber ... ^(kann ein paar Minuten dauern^)
for /r "%SRCDRV%:\Treiber" %%I in (*.inf) do drvload "%%I" >nul 2>&1
echo Fertig.
goto :pickdisk

:letterconflict
echo FEHLER: Kein freier Laufwerksbuchstabe fuer das neue System gefunden.
echo Loesung: Andere USB-Geraete abziehen und neu starten.
goto :ende

:log
echo %~1
echo %date% %time%  %~1>> "%LOG%"
goto :eof

:ende
echo.
pause
