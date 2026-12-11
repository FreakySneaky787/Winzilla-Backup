# ============================================================
#  SystemBackup.ps1  -  Einfaches System-Backup (Acronis-Light)
#  Sichert Laufwerk C: (und auf Wunsch weitere) als komprimiertes Image auf USB/ext. HDD.
#  Wiederherstellen: siehe LIESMICH.md / Restore.cmd
# ============================================================

$ErrorActionPreference = 'Stop'

# ---- Als Administrator neu starten, falls noetig ----
$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
    [Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin) {
    try {
        Start-Process powershell.exe -Verb RunAs -ArgumentList @(
            '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$PSCommandPath`"")
    } catch {
        Write-Host 'Admin-Rechte wurden abgelehnt. Ohne Admin-Rechte geht es nicht.' -ForegroundColor Red
        Read-Host 'Enter zum Beenden'
    }
    exit
}

$Host.UI.RawUI.WindowTitle = 'System-Backup (Administrator)'
$script:LogFile = $null

# ---- Markieren-Modus der Konsole abschalten ----
# Sonst haelt ein Klick ins Fenster ALLES an (auch DISM), bis man Esc drueckt.
try {
    if (-not ('SBConsole' -as [type])) {
        Add-Type -Name SBConsole -Namespace '' -MemberDefinition @'
[DllImport("kernel32.dll")] public static extern IntPtr GetStdHandle(int h);
[DllImport("kernel32.dll")] public static extern bool GetConsoleMode(IntPtr h, out uint m);
[DllImport("kernel32.dll")] public static extern bool SetConsoleMode(IntPtr h, uint m);
'@
    }
    $hIn = [SBConsole]::GetStdHandle(-10)   # Eingabe-Handle
    $mode = [uint32]0
    if ([SBConsole]::GetConsoleMode($hIn, [ref]$mode)) {
        # 0x40 = Markieren-Modus aus, 0x80 = Einstellung uebernehmen
        [void][SBConsole]::SetConsoleMode($hIn, [uint32](($mode -bor 0x80) -band 0xFFBF))
    }
} catch { }
$BackupFolderName = 'SystemBackup'
$Fat32Limit = 4000   # MB pro Teil-Datei bei FAT32
$script:MainDrive = [string]$env:SystemDrive[0]   # Windows-Laufwerk (wird immer gesichert)

# ---- Eigene Dateien beim Start in den Speicher laden ----
# (Falls das Script auf dem Stick liegt, der bei Menuepunkt 0 geloescht wird,
#  gehen die Dateien so nicht verloren und werden danach wieder auf den Stick geschrieben.)
$script:ToolFiles = @{}
$script:AllTools = @('SystemBackup.ps1', 'Backup-Starten.bat', 'Restore.cmd', 'RestoreMenu.cmd', 'LIESMICH.md')
foreach ($f in $script:AllTools) {
    $p = Join-Path $PSScriptRoot $f
    if (Test-Path -LiteralPath $p) { $script:ToolFiles[$f] = [IO.File]::ReadAllBytes($p) }
}

function Save-ToolFiles([string]$DestDir, [string[]]$Names) {
    [void][IO.Directory]::CreateDirectory($DestDir)
    foreach ($n in $Names) {
        if ($script:ToolFiles.ContainsKey($n)) { [IO.File]::WriteAllBytes([IO.Path]::Combine($DestDir, $n), $script:ToolFiles[$n]) }
    }
}

function Write-Log {
    param([string]$Text, [string]$Color = 'White')
    $line = '{0}  {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Text
    Write-Host $Text -ForegroundColor $Color
    # Log-Fehler (z.B. Laufwerk abgezogen) duerfen das Script nie abbrechen
    if ($script:LogFile) { try { Add-Content -Path $script:LogFile -Value $line -Encoding UTF8 -ErrorAction Stop } catch { } }
}

function Set-KeepAwake([bool]$On) {
    # Verhindert Energiesparmodus/Ruhezustand, solange ein langer Vorgang laeuft (Bildschirm darf ausgehen)
    try {
        if (-not ('SBPower' -as [type])) {
            Add-Type -Name SBPower -Namespace '' -MemberDefinition '[DllImport("kernel32.dll")] public static extern uint SetThreadExecutionState(uint esFlags);'
        }
        # ES_CONTINUOUS = 0x80000000, ES_SYSTEM_REQUIRED = 0x1
        if ($On) { [void][SBPower]::SetThreadExecutionState([uint32]'0x80000001') }
        else     { [void][SBPower]::SetThreadExecutionState([uint32]'0x80000000') }
    } catch { }
}

function Invoke-DismWithStatus {
    # Startet DISM und zeigt waehrenddessen Laufzeit + Image-Groesse an (Fenstertitel + alle 5 Min eine Zeile),
    # damit man sieht, dass es noch arbeitet - auch in der langen Phase ohne Fortschrittsbalken.
    param([string]$Arguments, [string]$WatchFile, [string]$WatchDrive)
    $p = Start-Process -FilePath "$env:SystemRoot\System32\dism.exe" -ArgumentList $Arguments -NoNewWindow -PassThru
    $null = $p.Handle   # noetig, damit ExitCode spaeter verfuegbar ist
    $t0 = Get-Date
    $lastLine = $t0
    Set-KeepAwake $true   # PC darf waehrend DISM nicht in Energiesparmodus gehen
    try {
    while (-not $p.WaitForExit(15000)) {
        $min  = [int]((Get-Date) - $t0).TotalMinutes
        $size = 0
        try { $size = ([IO.FileInfo]$WatchFile).Length } catch { }
        $status = '{0} Min, Image bisher {1}' -f $min, (Format-GB $size)
        $Host.UI.RawUI.WindowTitle = "System-Backup laeuft ... $status"
        if ($WatchDrive -and -not (Test-Path -LiteralPath "$WatchDrive\")) {
            Write-Host "`nWARNUNG: Ziel-Laufwerk $WatchDrive ist nicht mehr erreichbar!" -ForegroundColor Red
        }
        if (((Get-Date) - $lastLine).TotalMinutes -ge 5) {
            Write-Host "`n   ... arbeitet noch ($status) - bitte nicht abbrechen/abziehen" -ForegroundColor DarkGray
            if ($size -eq 0 -and $min -ge 60) {
                Write-Host '   (Steht nach 1 Std. noch 0 GB da? Task-Manager pruefen: Laeuft "Dism" mit Datentraeger-Last? Sonst Strg+C und neu starten.)' -ForegroundColor DarkGray
            }
            $lastLine = Get-Date
        }
    }
    } finally { Set-KeepAwake $false }
    $Host.UI.RawUI.WindowTitle = 'System-Backup (Administrator)'
    return $p.ExitCode
}

function Format-GB([double]$Bytes) { '{0:N1} GB' -f ($Bytes / 1GB) }

function Confirm-Yes([string]$Question) {
    $a = (Read-Host "$Question (j/n)").Trim()
    if ($a -match '^(j|ja|y|yes)$') { return $true }
    Write-Host 'Abgebrochen.' -ForegroundColor Yellow
    return $false
}

function Select-TargetDrive {
    $sysLetter = [string]$env:SystemDrive[0]
    $vols = @(Get-Volume | Where-Object {
        $_.DriveLetter -and [string]$_.DriveLetter -ne $sysLetter -and
        $_.DriveType -in 'Removable', 'Fixed' -and $_.Size -gt 0 -and
        $_.FileSystemLabel -ne 'BOOT'
    } | Sort-Object DriveLetter)

    if (-not $vols) { Write-Host 'Kein externes Laufwerk gefunden. USB-Stick/Festplatte anschliessen.' -ForegroundColor Red; return $null }

    Write-Host ''
    Write-Host 'Verfuegbare Laufwerke:'
    foreach ($v in $vols) {
        '  {0}:  {1,-20} {2,-6} frei {3} von {4}' -f $v.DriveLetter, $v.FileSystemLabel, $v.FileSystem,
            (Format-GB $v.SizeRemaining), (Format-GB $v.Size) | Write-Host
    }
    $letter = (Read-Host 'Ziel-Laufwerksbuchstabe (z.B. E)').Trim().TrimEnd(':', '\').ToUpper()
    $sel = $vols | Where-Object { [string]$_.DriveLetter -eq $letter } | Select-Object -First 1
    if (-not $sel) { Write-Host "Ungueltige Auswahl: '$letter'." -ForegroundColor Red; return $null }
    return $sel
}

function New-ExclusionConfig([string]$Path, [bool]$System = $true, [string[]]$Extra = @()) {
    # Dateien/Ordner, die nicht ins Image sollen (Pfade relativ zum Laufwerk)
    $ex = @('\$ntfs.log', '\hiberfil.sys', '\pagefile.sys', '\swapfile.sys', '\System Volume Information',
            '\RECYCLER', '\$Recycle.Bin', '\SystemBackup_tmp', '\SystemBackup_Shadow', '\SystemBackup')
    if ($System) {
        $ex += @('\Windows\CSC', '\Windows\Temp\*', '\Windows\SoftwareDistribution\Download\*', '\Windows.old',
                 '\Windows\MEMORY.DMP', '\Windows\Minidump', '\Users\*\AppData\Local\Temp\*', '\Users\*\AppData\Local\CrashDumps',
                 '\Users\*\OneDrive*')   # OneDrive: liegt in der Cloud; Nur-Cloud-Platzhalter lassen DISM in der Schattenkopie haengen
    }
    $ex += @($Extra | Where-Object { $_ })   # vom Benutzer ausgeschlossene grosse Dateien
    $txt = "[ExclusionList]`r`n" + ($ex -join "`r`n") + "`r`n`r`n[CompressionExclusionList]`r`n*.mp3`r`n*.zip`r`n*.cab`r`n\WINDOWS\inf\*.pnf`r`n"
    Set-Content -Path $Path -Value $txt -Encoding Unicode
}

function Convert-ToEsd([string]$Wim, [string]$Esd, [char]$DriveLetter, [string]$DismLog) {
    # Wandelt die WIM in eine ESD um (schreibt nach $Esd). Rueckgabe $true = ESD fertig und geprueft.
    # Die WIM loescht der Aufrufer.
    $wimSize = ([IO.FileInfo]$Wim).Length
    $free = (Get-Volume -DriveLetter $DriveLetter).SizeRemaining
    if ($free -lt [int64]($wimSize * 0.7)) {
        Write-Log "WARNUNG: Zu wenig Platz fuer die starke Komprimierung ($(Format-GB $free) frei). Es bleibt beim normalen Image." Yellow
        return $false
    }
    Write-Log 'Komprimiere stark (ESD). Das dauert nochmals laenger - PC wird dabei langsam ...'
    Remove-Item -LiteralPath $Esd -Force -ErrorAction SilentlyContinue
    $rc = Invoke-DismWithStatus -Arguments "/Export-Image /SourceImageFile:`"$Wim`" /SourceIndex:1 /DestinationImageFile:`"$Esd`" /Compress:recovery /LogPath:`"$DismLog`"" -WatchFile $Esd -WatchDrive "${DriveLetter}:"
    $okEsd = $false
    if ($rc -eq 0 -and [IO.File]::Exists($Esd)) {
        & dism.exe /Get-WimInfo /WimFile:"$Esd" /Index:1 | Out-Null
        $okEsd = ($LASTEXITCODE -eq 0)
    }
    if ($okEsd) {
        Write-Log "Stark komprimiert: $(Format-GB ([IO.FileInfo]$Esd).Length) statt $(Format-GB $wimSize)." Green
        return $true
    }
    Remove-Item -LiteralPath $Esd -Force -ErrorAction SilentlyContinue
    Write-Log "WARNUNG: Starke Komprimierung fehlgeschlagen (Code $rc). Es bleibt beim normalen Image." Yellow
    return $false
}

function Convert-TargetToExFat($Vol) {
    # FAT32 erlaubt nur Dateien bis 4 GB -> Image muss gesplittet werden, ESD geht nicht.
    # Bietet an, das Laufwerk auf exFAT umzuformatieren. Rueckgabe: das (evtl. neue) Volume, $null = Abbruch.
    $L = [string]$Vol.DriveLetter
    Write-Host ''
    Write-Host "Laufwerk ${L}: ist FAT32 - darauf sind nur Dateien bis 4 GB moeglich:" -ForegroundColor Yellow
    Write-Host '  - das Image muss in Teile gesplittet werden (braucht zwischendurch viel Platz auf C:)'
    Write-Host '  - starke Komprimierung (ESD) geht nicht'
    Write-Host "Empfehlung: ${L}: auf exFAT umformatieren. Danach geht beides." -ForegroundColor Yellow

    # Sicherheit: nie eine Partition der System-Festplatte formatieren
    try {
        $part = Get-Partition -DriveLetter $Vol.DriveLetter -ErrorAction Stop
        $disk = Get-Disk -Number $part.DiskNumber -ErrorAction Stop
        if ($disk.IsSystem -or $disk.IsBoot) {
            Write-Host "${L}: liegt auf der System-Festplatte und wird nicht umformatiert. FAT32 wird behalten."
            return $Vol
        }
    } catch {
        Write-Host "Festplatte von ${L}: nicht ermittelbar - wird sicherheitshalber nicht umformatiert." -ForegroundColor Yellow
        return $Vol
    }

    $files = @(Get-ChildItem -LiteralPath "${L}:\" -Force -ErrorAction SilentlyContinue | Where-Object Name -ne 'System Volume Information')
    Write-Host ("ACHTUNG: Beim Umformatieren wird ALLES auf {0}: geloescht! (belegt: {1}, {2} Eintraege)" -f $L,
        (Format-GB ($Vol.Size - $Vol.SizeRemaining)), $files.Count) -ForegroundColor Red
    $a = (Read-Host "${L}: auf exFAT umformatieren? JA eintippen (sonst bleibt FAT32)").Trim()
    if ($a -ne 'ja') { Write-Host 'FAT32 wird behalten.'; return $Vol }

    $label = if ($Vol.FileSystemLabel) { $Vol.FileSystemLabel } else { 'BACKUP' }
    try {
        Format-Volume -DriveLetter $Vol.DriveLetter -FileSystem exFAT -NewFileSystemLabel $label -Confirm:$false -ErrorAction Stop | Out-Null
    } catch {
        Write-Host "FEHLER beim Umformatieren: $($_.Exception.Message)" -ForegroundColor Red
        return $null
    }
    $new = Get-Volume -DriveLetter $Vol.DriveLetter
    # Tool sofort wieder auf das Laufwerk schreiben (falls es von dort gestartet wurde, ist es jetzt weg)
    Save-ToolFiles "${L}:\" @('Restore.cmd', 'LIESMICH.md')
    Save-ToolFiles "${L}:\Backup-Script" $script:AllTools
    Write-Host ("{0}: ist jetzt exFAT ({1} frei)." -f $L, (Format-GB $new.SizeRemaining)) -ForegroundColor Green
    return $new
}

function Set-DefenderSkip([bool]$On, [string[]]$Paths = @(), [bool]$WithDism = $true) {
    # Nimmt waehrend des Backups NUR dism.exe und die Backup-Ordner (Ziel/Zwischenlager) vom
    # Echtzeit-Virenscan aus. Sonst scannt der Defender jede gelesene Datei und jedes geschriebene
    # Image mit - das Backup wird extrem langsam. Danach wird alles wieder entfernt.
    # Die Markierungsdatei merkt sich, was WIR hinzugefuegt haben: Das wird auch nach einem harten
    # Abbruch beim naechsten Start entfernt. Schon vorher vorhandene Ausnahmen werden nie geloescht.
    $marker = Join-Path $env:ProgramData 'SystemBackup_defender.flag'
    try {
        if ($On) {
            $pref  = Get-MpPreference -ErrorAction Stop
            $added = @()
            $proc  = "$env:SystemRoot\System32\Dism.exe"
            if ($WithDism -and @($pref.ExclusionProcess) -notcontains $proc) {
                Add-MpPreference -ExclusionProcess $proc -ErrorAction Stop
                $added += "P|$proc"
            }
            foreach ($pth in $Paths) {
                if (-not $pth -or @($pref.ExclusionPath) -contains $pth) { continue }
                Add-MpPreference -ExclusionPath $pth -ErrorAction Stop
                $added += "D|$pth"
            }
            if ($added) {
                Add-Content -LiteralPath $marker -Value $added
                if ($WithDism) { Write-Log "Virenscanner: DISM und Backup-Ordner fuer die Dauer des Backups ausgenommen (Rest des PCs bleibt geschuetzt)." }
                else { Write-Log "Virenscanner: Zielordner $($Paths -join ', ') voruebergehend ausgenommen (Rest des PCs bleibt geschuetzt)." }
            }
        } elseif (Test-Path -LiteralPath $marker) {
            foreach ($l in Get-Content -LiteralPath $marker) {
                if ($l -match '^P\|(.+)$') { Remove-MpPreference -ExclusionProcess $Matches[1] -ErrorAction SilentlyContinue }
                elseif ($l -match '^D\|(.+)$') { Remove-MpPreference -ExclusionPath $Matches[1] -ErrorAction SilentlyContinue }
            }
            Remove-Item -LiteralPath $marker -Force
            Write-Log 'Virenscanner: Ausnahmen wieder entfernt.'
        }
    } catch {
        Write-Log "Hinweis: Virenscanner-Einstellung nicht moeglich ($($_.Exception.Message)). Backup laeuft trotzdem, nur langsamer." Yellow
    }
}

function Set-UsbSuspend([bool]$Off) {
    # Schaltet waehrend des Backups "Selektives USB-Energiesparen" aus. Sonst legt Windows externe
    # USB-Festplatten/SSDs ab und zu kurz schlafen -> Laufwerk ist weg -> DISM bricht ab (Code 6/21).
    # Die alten Werte stehen in einer Markierungsdatei und werden danach (auch nach einem harten
    # Abbruch beim naechsten Start) genau so wiederhergestellt.
    $marker = Join-Path $env:ProgramData 'SystemBackup_usb.flag'
    $sub = '2a737441-1930-4402-8d77-b2bebba308a3'
    $set = '48e6b7a6-50f5-4782-a5d4-53bb8f07e226'
    try {
        if ($Off) {
            if (Test-Path -LiteralPath $marker) { return }
            $scheme = [regex]::Match((powercfg /getactivescheme | Out-String), '[0-9a-fA-F]{8}(-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}').Value
            $hex = @([regex]::Matches((powercfg /q $scheme $sub $set | Out-String), '0x[0-9a-fA-F]{8}') | ForEach-Object { [Convert]::ToInt32($_.Value, 16) })
            if (-not $scheme -or $hex.Count -lt 2) { throw 'Einstellung nicht gefunden' }
            $ac = $hex[-2]; $dc = $hex[-1]
            if ($ac -eq 0 -and $dc -eq 0) { return }
            Set-Content -LiteralPath $marker -Value "$scheme|$ac|$dc"
            powercfg /setacvalueindex $scheme $sub $set 0 | Out-Null
            powercfg /setdcvalueindex $scheme $sub $set 0 | Out-Null
            powercfg /setactive $scheme | Out-Null
            Write-Log 'USB-Energiesparen fuer die Dauer des Backups ausgeschaltet (USB-Laufwerk wird nicht schlafen gelegt).'
        } elseif (Test-Path -LiteralPath $marker) {
            $p = (Get-Content -LiteralPath $marker -TotalCount 1) -split '\|'
            if ($p.Count -eq 3) {
                powercfg /setacvalueindex $p[0] $sub $set ([int]$p[1]) | Out-Null
                powercfg /setdcvalueindex $p[0] $sub $set ([int]$p[2]) | Out-Null
                powercfg /setactive SCHEME_CURRENT | Out-Null
            }
            Remove-Item -LiteralPath $marker -Force
            Write-Log 'USB-Energiesparen wieder auf den alten Wert gestellt.'
        }
    } catch {
        Write-Log "Hinweis: USB-Energiesparen konnte nicht geaendert werden ($($_.Exception.Message))." Yellow
    }
}

function Remove-OldShadow([string]$IdFile) {
    # Schattenkopie eines abgebrochenen Laufs entfernen
    if (Test-Path -LiteralPath $IdFile) {
        $oldId = (Get-Content -LiteralPath $IdFile -Raw).Trim()
        Get-CimInstance Win32_ShadowCopy | Where-Object ID -eq $oldId | Remove-CimInstance -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath $IdFile -Force
        Write-Log 'Alte Schattenkopie eines abgebrochenen Backups entfernt.'
    }
}

function Backup-OneVolume {
    # Sichert EIN Laufwerk: Schattenkopie -> WIM (im Zwischenlager oder direkt im Ziel)
    # -> danach ESD / 4-GB-Teile / Verschieben ins Ziel. Rueckgabe: ausgepackte Groesse in Bytes.
    param([string]$Letter, [string]$Base, [string]$OutDir, [string]$StageDir, [string]$TargetLetter,
          [bool]$UseEsd, [bool]$Fat32, [bool]$IsSystem, [string]$DismLog, [string]$Stamp,
          [string]$Compress = 'max', [string[]]$Extra = @())
    $src    = "${Letter}:"
    $drive  = "${TargetLetter}:"
    $cfg    = Join-Path $env:TEMP 'SystemBackup_wimscript.ini'
    $link   = Join-Path $env:SystemDrive 'SystemBackup_Shadow'
    $idFile = Join-Path $env:ProgramData 'SystemBackup_shadow.id'
    $staged = ($StageDir -ne $OutDir)
    $wim    = Join-Path $StageDir "$Base.wim"
    $shadow = $null
    try {
        Write-Log "--- Laufwerk $src ---" Cyan
        New-ExclusionConfig $cfg $IsSystem $Extra
        if (Test-Path -LiteralPath $link) { cmd /c rmdir "$link" | Out-Null }
        Remove-OldShadow $idFile
        New-Item -ItemType Directory -Path $StageDir -Force | Out-Null
        Remove-Item -LiteralPath $wim -Force -ErrorAction SilentlyContinue

        # 1) Schattenkopie (Momentaufnahme). Geht nur bei NTFS/ReFS.
        Write-Log "Erstelle Schattenkopie (VSS) von $src ..."
        $code = '?'
        try {
            $res = Invoke-CimMethod -ClassName Win32_ShadowCopy -MethodName Create -Arguments @{ Volume = "$src\"; Context = 'ClientAccessible' }
            $code = $res.ReturnValue
            if ($code -eq 0) { $shadow = Get-CimInstance Win32_ShadowCopy | Where-Object ID -eq $res.ShadowID | Select-Object -First 1 }
        } catch { $code = $_.Exception.Message }
        if ($shadow) {
            Set-Content -LiteralPath $idFile -Value $shadow.ID   # fuer Aufraeumen nach hartem Abbruch
            Write-Log "Schattenkopie: $($shadow.DeviceObject)"
            cmd /c mklink /d "$link" "$($shadow.DeviceObject)\" | Out-Null
            if ($LASTEXITCODE -ne 0) { throw 'Konnte Verknuepfung zur Schattenkopie nicht erstellen.' }
            $captureDir = $link
        } elseif ($IsSystem) {
            throw "Schattenkopie fehlgeschlagen (Code $code)."
        } else {
            Write-Log "WARNUNG: Keine Schattenkopie moeglich (Code $code, z.B. bei FAT32/exFAT). $src wird direkt gelesen - dort jetzt nichts aendern." Yellow
            $captureDir = "$src\\"   # doppelter Backslash, sonst maskiert \" das Anfuehrungszeichen (DISM Fehler 87)
        }
        if ($IsSystem -and -not (Test-Path -LiteralPath (Join-Path $captureDir 'Windows'))) { throw 'Schattenkopie ist nicht lesbar (Windows-Ordner fehlt).' }

        # 2) Image erstellen
        Write-Log "Erstelle komprimiertes Image von $src$(if ($staged) { " (Zwischenlager $StageDir)" }). Das kann lange dauern!"
        Write-Host '   Phase 1: DISM durchsucht alle Dateien - hier gibt es lange KEINEN Fortschrittsbalken.' -ForegroundColor Yellow
        Write-Host '   Phase 2: Fortschrittsbalken erscheint. Laufzeit steht im Fenstertitel + alle 5 Min hier.' -ForegroundColor Yellow
        Write-Host '   Laufwerke NICHT abziehen, Fenster NICHT schliessen.' -ForegroundColor Yellow
        $dismArgs = "/Capture-Image /ImageFile:`"$wim`" /CaptureDir:`"$captureDir`" /Name:`"$Base $Stamp`" " +
                    "/Description:`"$($env:COMPUTERNAME) $src`" /Compress:$Compress /ConfigFile:`"$cfg`" /LogPath:`"$DismLog`""
        $rc = Invoke-DismWithStatus -Arguments $dismArgs -WatchFile $wim -WatchDrive $drive
        if ($rc -ne 0) { throw "DISM Capture von $src fehlgeschlagen (Code $rc). Details: $DismLog" }

        $wimSize = ([IO.FileInfo]$wim).Length
        Write-Log "Image-Groesse $src : $(Format-GB $wimSize)"
        if ($IsSystem -and $wimSize -lt 1GB) { throw 'Image ist verdaechtig klein (< 1 GB) - Schattenkopie wurde wohl nicht richtig gelesen.' }
        $vol = Get-Volume -DriveLetter $Letter
        $expanded = [int64]($vol.Size - $vol.SizeRemaining)
        try { $expanded = [int64](Get-WindowsImage -ImagePath $wim -Index 1 -ErrorAction Stop).ImageSize } catch { }

        # 3) Endgueltige Form ins Ziel bringen
        if ($UseEsd -and (Convert-ToEsd -Wim $wim -Esd "$OutDir\$Base.esd" -DriveLetter $TargetLetter -DismLog $DismLog)) {
            Remove-Item -LiteralPath $wim -Force
        } elseif ($Fat32 -and $wimSize -le ($Fat32Limit * 1MB)) {
            # Kleiner als 4 GB: passt auch auf FAT32 am Stueck (DISM kann so kleine Images gar nicht teilen)
            Write-Log "Image ist kleiner als 4 GB - kein Aufteilen noetig. Kopiere nach $drive ..."
            Move-Item -LiteralPath $wim -Destination "$OutDir\$Base.wim" -Force
        } elseif ($Fat32) {
            Write-Log 'Teile Image in 4-GB-Stuecke fuer FAT32 ...'
            $rc = Invoke-DismWithStatus -Arguments "/Split-Image /ImageFile:`"$wim`" /SWMFile:`"$OutDir\$Base.swm`" /FileSize:$Fat32Limit /LogPath:`"$DismLog`"" -WatchFile "$OutDir\$Base.swm" -WatchDrive $drive
            if ($rc -ne 0) { throw "DISM Split fehlgeschlagen (Code $rc)." }
            Remove-Item -LiteralPath $wim -Force
        } elseif ($staged) {
            $free = (Get-Volume -DriveLetter $TargetLetter).SizeRemaining
            if ($free -lt ($wimSize + 50MB)) { throw "Das Image ($(Format-GB $wimSize)) passt nicht auf $drive ($(Format-GB $free) frei)." }
            Write-Log "Kopiere Image vom Zwischenlager nach $drive (kann einige Minuten dauern) ..."
            Set-KeepAwake $true
            try { Move-Item -LiteralPath $wim -Destination "$OutDir\$Base.wim" -Force } finally { Set-KeepAwake $false }
        }
        return [int64]$expanded
    }
    finally {
        if (Test-Path -LiteralPath $link) { cmd /c rmdir "$link" | Out-Null }
        if ($shadow) {
            $shadow | Remove-CimInstance -ErrorAction SilentlyContinue
            Remove-Item -LiteralPath $idFile -Force -ErrorAction SilentlyContinue
            Write-Log 'Schattenkopie entfernt.'
        }
        Remove-Item -LiteralPath $cfg -Force -ErrorAction SilentlyContinue
        if ($staged) { Remove-Item -LiteralPath $wim -Force -ErrorAction SilentlyContinue }
    }
}

function Select-ExtraVolumes([string]$TargetLetter) {
    # Weitere Laufwerke (D:, E: ...) zum Mitsichern auswaehlen
    $main = [string]$script:MainDrive
    $cands = @(Get-Volume | Where-Object {
        $_.DriveLetter -and ([string]$_.DriveLetter -notin @($main, $TargetLetter)) -and
        $_.DriveType -in 'Removable', 'Fixed' -and $_.Size -gt 0 -and $_.FileSystem -and $_.FileSystemLabel -ne 'BOOT'
    } | Sort-Object DriveLetter)
    if (-not $cands) { return @() }
    Write-Host ''
    Write-Host 'Diese Laufwerke koennen zusaetzlich gesichert werden:'
    foreach ($v in $cands) {
        '  {0}:  {1,-20} {2,-6} belegt {3} von {4}' -f $v.DriveLetter, $v.FileSystemLabel, $v.FileSystem,
            (Format-GB ($v.Size - $v.SizeRemaining)), (Format-GB $v.Size) | Write-Host
    }
    $in = (Read-Host "Buchstaben eingeben (z.B. D oder D E), Enter = nur ${main}:").ToUpper()
    $sel = @()
    foreach ($l in @($in -split '[\s,;:\\]+' | Where-Object { $_ })) {
        $v = $cands | Where-Object { [string]$_.DriveLetter -eq $l } | Select-Object -First 1
        if (-not $v) { Write-Host "'$l' steht nicht in der Liste - wird ignoriert." -ForegroundColor Yellow; continue }
        if (@($sel | Where-Object { $_.DriveLetter -eq $v.DriveLetter }).Count -eq 0) { $sel += $v }
    }
    return $sel   # Aufrufer packt mit @() wieder in ein Array (auch bei 0 oder 1 Eintrag)
}

function Select-StagingDir([string]$TargetLetter, [int64]$NeedStage) {
    # Zwischenlager: dort entsteht zuerst das grosse WIM-Image, aufs Ziel kommt nur das fertige Ergebnis
    $cands = @(Get-Volume | Where-Object {
        $_.DriveLetter -and [string]$_.DriveLetter -ne $TargetLetter -and $_.DriveType -in 'Removable', 'Fixed' -and
        $_.FileSystem -in 'NTFS', 'ReFS', 'exFAT' -and $_.FileSystemLabel -ne 'BOOT'
    } | Sort-Object SizeRemaining -Descending)
    if (-not $cands) { Write-Host 'Kein anderes Laufwerk (NTFS/exFAT) fuer ein Zwischenlager vorhanden.' -ForegroundColor Yellow; return $null }
    Write-Host ("Moegliche Zwischenlager (gebraucht werden ca. {0}, danach wird alles wieder geloescht):" -f (Format-GB $NeedStage))
    foreach ($v in $cands) {
        $hint = if ($v.SizeRemaining -ge $NeedStage) { 'passt' } else { 'eher zu klein' }
        '  {0}:  {1,-20} frei {2}  ({3})' -f $v.DriveLetter, $v.FileSystemLabel, (Format-GB $v.SizeRemaining), $hint | Write-Host
    }
    $best = [string]$cands[0].DriveLetter
    $in = (Read-Host "Laufwerk fuer das Zwischenlager (Enter = $best, 0 = keins)").Trim().TrimEnd(':', '\').ToUpper()
    if ($in -eq '0') { return $null }
    if (-not $in) { $in = $best }
    $v = $cands | Where-Object { [string]$_.DriveLetter -eq $in } | Select-Object -First 1
    if (-not $v) { Write-Host "Ungueltige Auswahl: '$in'." -ForegroundColor Red; return $null }
    return "$($v.DriveLetter):\SystemBackup_tmp"
}

function Get-CloudRoots {
    # Alle bei Windows registrierten Cloud-Sync-Ordner (OneDrive, SharePoint-Bibliotheken, Dropbox,
    # Google Drive, iCloud ...), fuer alle Benutzer. Die liegen oft NICHT unter "OneDrive*".
    $base = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Explorer\SyncRootManager'
    $roots = foreach ($k in @(Get-ChildItem -LiteralPath $base -ErrorAction SilentlyContinue)) {
        $u = Get-ItemProperty -LiteralPath (Join-Path $k.PSPath 'UserSyncRoots') -ErrorAction SilentlyContinue
        if ($u) { $u.PSObject.Properties | Where-Object { $_.Name -notlike 'PS*' -and $_.Value -is [string] } | ForEach-Object { $_.Value.TrimEnd('\') } }
    }
    @($roots | Where-Object { $_ -match '^[A-Za-z]:\\.' } | Sort-Object -Unique)
}

function Get-SkippedSize([string]$Letter, [bool]$System, [string[]]$CloudRoots) {
    # Wie viel vom belegten Platz kommt gar nicht ins Image? (siehe New-ExclusionConfig)
    # Nur fuer die Schaetzung - ein Fehler hier darf nie das Backup verhindern.
    $r = "${Letter}:\"
    $sum = [int64]0
    foreach ($f in 'pagefile.sys', 'hiberfil.sys', 'swapfile.sys') {
        $i = Get-Item -LiteralPath "$r$f" -Force -ErrorAction SilentlyContinue
        if ($i) { $sum += $i.Length }
    }
    $dirs = @($CloudRoots)
    if ($System) {
        $dirs += @("${r}Windows\Temp", "${r}Windows\SoftwareDistribution\Download", "${r}Windows.old", "${r}Windows\Minidump")
        $dirs += @(Get-ChildItem -LiteralPath "${r}Users" -Directory -Force -ErrorAction SilentlyContinue |
                   ForEach-Object { "$($_.FullName)\AppData\Local\Temp"; "$($_.FullName)\AppData\Local\CrashDumps" })
        $dmp = Get-Item -LiteralPath "${r}Windows\MEMORY.DMP" -Force -ErrorAction SilentlyContinue
        if ($dmp) { $sum += $dmp.Length }
    }
    foreach ($d in $dirs) {
        if (-not (Test-Path -LiteralPath $d)) { continue }
        # Nur-Cloud-Platzhalter (Offline/Recall-Attribute) belegen lokal keinen Platz -> nicht mitzaehlen
        $s = (Get-ChildItem -LiteralPath $d -Recurse -File -Force -ErrorAction SilentlyContinue |
              Where-Object { -not ([int64]$_.Attributes -band 0x441000) } | Measure-Object Length -Sum).Sum
        if ($s) { $sum += [int64]$s }
    }
    $sum
}

function Find-BigFiles([string]$Root, [int64]$Min) {
    # Sucht Dateien ab $Min Bytes. Folgt keinen Verknuepfungen (Junctions), ueberspringt gesperrte Ordner.
    $skip = @('pagefile.sys', 'hiberfil.sys', 'swapfile.sys')
    $stack = New-Object System.Collections.Stack
    $stack.Push([IO.DirectoryInfo]$Root)
    while ($stack.Count -gt 0) {
        $d = $stack.Pop()
        try {
            foreach ($e in $d.EnumerateFileSystemInfos()) {
                if ($e -is [IO.DirectoryInfo]) {
                    if (-not ($e.Attributes -band [IO.FileAttributes]::ReparsePoint) -and
                        $e.Name -notin 'System Volume Information', 'SystemBackup_Shadow', 'SystemBackup_tmp') { $stack.Push($e) }
                } elseif ($e.Length -ge $Min -and $e.Name -notin $skip) { $e }
            }
        } catch { }
    }
}

function Select-BigFiles($Items) {
    # Bietet an, sehr grosse Dateien (ab 30 GB) vom Backup AUSZUSCHLIESSEN. Auf dem PC wird nichts geloescht.
    Write-Host ''
    Write-Host 'Option: Sehr grosse Dateien (ab 30 GB, z.B. virtuelle Maschinen) suchen und auf Wunsch vom Backup ausschliessen.'
    $a = (Read-Host 'Nach sehr grossen Dateien suchen? (j/n)').Trim()
    if ($a -notmatch '^(j|ja|y|yes)$') { return }
    Write-Host 'Suche sehr grosse Dateien (ab 30 GB) - dauert 1-3 Minuten ...'
    $big = @()
    foreach ($it in $Items) {
        foreach ($f in @(Find-BigFiles "$($it.Letter):\" 30GB)) { $big += [pscustomobject]@{ Item = $it; File = $f } }
    }
    if (-not $big) { Write-Host 'Keine Dateien ab 30 GB gefunden.'; return }
    $big = @($big | Sort-Object { $_.File.Length } -Descending)

    Write-Host ''
    Write-Host 'Diese Dateien sind sehr gross und machen das Backup deutlich langsamer und groesser:' -ForegroundColor Yellow
    for ($i = 0; $i -lt $big.Count; $i++) {
        '  {0,2} = {1,9}  {2}' -f ($i + 1), (Format-GB $big[$i].File.Length), $big[$i].File.FullName | Write-Host
    }
    Write-Host ''
    Write-Host '  ===========================  WARNUNG  ===========================' -ForegroundColor Red
    Write-Host '  Ausgeschlossene Dateien sind NICHT im Backup!' -ForegroundColor Red
    Write-Host '  Nach dem Wiederherstellen FEHLEN sie - endgueltig und ohne Ersatz.' -ForegroundColor Red
    Write-Host '  Beispiele: ext4.vhdx        = alle Daten einer WSL-Linux-Installation' -ForegroundColor Red
    Write-Host '             .vdi .vhdx .vmdk = eine komplette virtuelle Maschine' -ForegroundColor Red
    Write-Host '  Nur ausschliessen, was woanders gesichert ist oder nicht mehr gebraucht wird.' -ForegroundColor Red
    Write-Host '  ================================================================' -ForegroundColor Red
    Write-Host '  (Auf diesem PC wird NICHTS geloescht - die Dateien kommen nur nicht ins Backup.)'
    $in = (Read-Host 'Nummern zum AUSSCHLIESSEN (z.B. 1 3), A = alle, Enter = nichts ausschliessen').Trim()
    if (-not $in) { Write-Host 'Es wird nichts ausgeschlossen.'; return }
    $sel = @()
    if ($in -match '^[Aa]$') { $sel = $big }
    else {
        foreach ($t in @($in -split '[\s,;]+' | Where-Object { $_ })) {
            if ($t -match '^\d+$' -and [int]$t -ge 1 -and [int]$t -le $big.Count) {
                if ($sel -notcontains $big[[int]$t - 1]) { $sel += $big[[int]$t - 1] }
            } else { Write-Host "'$t' ist keine gueltige Nummer - wird ignoriert." -ForegroundColor Yellow }
        }
    }
    if (-not $sel) { Write-Host 'Es wird nichts ausgeschlossen.'; return }

    Write-Host ''
    Write-Host 'Diese Dateien werden NICHT gesichert:' -ForegroundColor Red
    foreach ($b in $sel) { '  {0,9}  {1}' -f (Format-GB $b.File.Length), $b.File.FullName | Write-Host -ForegroundColor Red }
    $ok = (Read-Host 'Wirklich ausschliessen? Sie fehlen nach einem Restore! Zum Bestaetigen JA eintippen').Trim()
    if ($ok -ne 'ja') { Write-Host 'Abgebrochen - es wird nichts ausgeschlossen.' -ForegroundColor Yellow; return }
    foreach ($b in $sel) {
        $b.Item.Excl += ('\' + $b.File.FullName.Substring(3))   # Pfad relativ zum Laufwerk, z.B. \Users\...\ext4.vhdx
        $b.Item.ExclFull += $b.File.FullName
        $b.Item.Used = [int64]($b.Item.Used - $b.File.Length)
    }
    Write-Host "$($sel.Count) Datei(en) werden beim Backup ausgelassen." -ForegroundColor Yellow
}

function Start-SystemBackup {
    $target = Select-TargetDrive
    if (-not $target) { return }
    if ($target.FileSystem -eq 'FAT32') {
        $target = Convert-TargetToExFat $target
        if (-not $target) { return }
    }

    $T       = [string]$target.DriveLetter
    $drive   = "${T}:"
    $outDir  = "$drive\$BackupFolderName"
    $stamp   = Get-Date -Format 'yyyy-MM-dd_HHmm'
    $isFat32 = $target.FileSystem -eq 'FAT32'
    $main    = [string]$script:MainDrive
    if ($T -eq $main) { Write-Host "Das Ziel darf nicht ${main}: selbst sein." -ForegroundColor Red; return }

    # Welche Laufwerke? C: immer, weitere optional
    $vols = @(Get-Volume -DriveLetter $main) + @(Select-ExtraVolumes $T)
    $items = @(foreach ($v in $vols) {
        $L = [string]$v.DriveLetter
        $used = [int64]($v.Size - $v.SizeRemaining)
        [pscustomobject]@{
            Vol = $v; Letter = $L; Used = $used; Data = $used; Est = [int64]0; Excl = @(); ExclFull = @(); CloudFull = @()
            IsSystem = ($L -eq [string]$env:SystemDrive[0]); Base = if ($L -eq $main) { 'image' } else { "data_$L" }
        }
    })
    # Cloud-Sync-Ordner (OneDrive, SharePoint, Dropbox ...) immer ausschliessen: Dateien, die nur in
    # der Cloud liegen, kann DISM aus der Schattenkopie nicht laden -> Abbruch mit Code 6.
    # Die Daten liegen ja in der Cloud und kommen nach der Anmeldung auf dem neuen PC wieder.
    $cloud = @(Get-CloudRoots)
    foreach ($it in $items) {
        foreach ($c in $cloud) {
            if ($c.Length -gt 3 -and $c.StartsWith("$($it.Letter):\", [StringComparison]::OrdinalIgnoreCase)) {
                $it.Excl += '\' + $c.Substring(3)
                $it.CloudFull += $c
            }
        }
    }
    foreach ($it in $items) { foreach ($c in $it.CloudFull) { Write-Host "Cloud-Ordner wird nicht gesichert (liegt in der Cloud): $c" -ForegroundColor DarkYellow } }

    # Sehr grosse Dateien (ab 30 GB) optional vom Backup ausschliessen
    Select-BigFiles $items

    # Modus: Normal (klein, langsam) oder Schnell
    Write-Host ''
    Write-Host 'Wie soll gesichert werden?'
    Write-Host '  1 = Normal   - kleinstes Image, dauert lange'
    Write-Host '  2 = Schnell  - ca. 2-3x schneller, Image dafuer ca. 10-20 % groesser'
    $fast = ((Read-Host 'Modus (1/2, Enter = 1)').Trim() -eq '2')
    $compress = if ($fast) { 'fast' } else { 'max' }
    # Erfahrungswert: Schnell-Modus ergab ca. 46-49 % der gesicherten Daten -> mit etwas Reserve
    $factor   = if ($fast) { 0.55 } else { 0.5 }
    Write-Host 'Berechne Platzbedarf (Temp, Auslagerungsdatei, Cloud-Ordner werden abgezogen) ...'
    foreach ($it in $items) {
        $skip = [int64]0
        try { $skip = [int64](Get-SkippedSize $it.Letter $it.IsSystem $it.CloudFull) } catch { }
        $it.Data = [int64][math]::Max(0, $it.Used - $skip)
        $it.Est  = [int64]($it.Data * $factor)
    }

    $estimate = [int64](($items | Measure-Object Est -Sum).Sum)
    $maxWim   = [int64](($items | Measure-Object Est -Maximum).Maximum)
    $esdEst   = [int64]($estimate * 0.7)

    Write-Host ''
    foreach ($it in $items) { Write-Host ("Belegt auf {0}: {1}, davon ins Backup ca. {2}  -> Image ca. {3}" -f $it.Letter, (Format-GB $it.Used), (Format-GB $it.Data), (Format-GB $it.Est)) }
    if ($fast) { Write-Host ("Schaetzung gesamt (Schnell-Modus): ca. {0}" -f (Format-GB $estimate)) }
    else { Write-Host ("Schaetzung gesamt: normal ca. {0}, stark komprimiert (ESD) ca. {1}" -f (Format-GB $estimate), (Format-GB $esdEst)) }
    Write-Host "Frei auf $drive : $(Format-GB $target.SizeRemaining)"

    # Optional: zusaetzlich ins ESD-Format umwandeln (LZMS, ca. 25-35 % kleiner).
    # Geht nicht auf FAT32, weil ESD-Dateien nicht in 4-GB-Teile gesplittet werden koennen.
    $useEsd = $false
    if (-not $isFat32 -and -not $fast) {
        Write-Host ''
        Write-Host 'Option: Zusaetzlich STARK komprimieren (ESD). Spart ca. 25-35 % Platz, dauert aber deutlich laenger.'
        $a = (Read-Host 'Stark komprimieren? (j/n)').Trim()
        $useEsd = $a -match '^(j|ja|y|yes)$'
    }
    $final = if ($useEsd) { $esdEst } else { $estimate }

    # Platz: DISM kann nicht direkt als ESD sichern - zuerst entsteht immer das normale Image.
    # Ohne Zwischenlager liegen bei ESD kurz beide Versionen auf dem Ziel.
    $needNoStage = if ($useEsd) { $final + $maxWim } else { $final }
    $stageDir = $outDir
    if ($isFat32 -or $target.SizeRemaining -lt $needNoStage) {
        Write-Host ''
        if ($isFat32) {
            Write-Host 'Ziel ist FAT32: Das Image entsteht zuerst in einem Zwischenlager und wird dann in 4-GB-Teile aufgeteilt.' -ForegroundColor Yellow
        } else {
            Write-Host ("Auf {0} wird es eng: zwischendurch braucht es ca. {1}, frei sind {2}." -f $drive, (Format-GB $needNoStage), (Format-GB $target.SizeRemaining)) -ForegroundColor Yellow
            Write-Host 'Mit einem ZWISCHENLAGER entsteht das grosse Image zuerst auf einem anderen Laufwerk.'
            Write-Host "Auf $drive kommt dann nur das fertige Ergebnis (ca. $(Format-GB $final))."
        }
        $s = Select-StagingDir $T $maxWim
        if ($s) { $stageDir = $s }
        elseif ($isFat32) { Write-Host 'Ohne Zwischenlager geht es auf FAT32 nicht.' -ForegroundColor Red; return }
    }
    $needTarget = if ($stageDir -ne $outDir) { $final } else { $needNoStage }
    if ($target.SizeRemaining -lt $needTarget) {
        Write-Host ''
        Write-Host "FEHLER: Auf $drive sind nur $(Format-GB $target.SizeRemaining) frei, gebraucht werden voraussichtlich ca. $(Format-GB $needTarget)." -ForegroundColor Red
        Write-Host 'Das Backup wuerde mittendrin abbrechen. Loesungen: groesseres Ziel, weniger Laufwerke oder vorher aufraeumen.' -ForegroundColor Red
        if (-not (Confirm-Yes 'Trotzdem versuchen (Schaetzung kann zu hoch sein)?')) { return }
    }

    $old = @(Get-ChildItem -LiteralPath $outDir -File -ErrorAction SilentlyContinue | Where-Object Name -match '^(image|data_)')
    if ($old) {
        if (-not (Confirm-Yes "Auf $drive gibt es schon ein Backup. Ueberschreiben?")) { return }
    }
    $names = ($items | ForEach-Object { "$($_.Letter):" }) -join ', '
    Write-Host ''
    Write-Host 'Der Windows-Virenscanner prueft jede Datei mit, die DISM liest - das macht das Backup oft VIEL langsamer.'
    Write-Host 'Empfehlung: Nur DISM und die Backup-Ordner waehrend des Backups vom Scan ausnehmen. Danach wird das automatisch rueckgaengig gemacht.'
    $a = (Read-Host 'DISM waehrend des Backups vom Virenscan ausnehmen? (j/n)').Trim()
    $skipAv = $a -match '^(j|ja|y|yes)$'
    if (-not (Confirm-Yes "Backup von $names nach $outDir starten?")) { return }

    New-Item -ItemType Directory -Path $outDir -Force | Out-Null
    $old | Remove-Item -Force -ErrorAction SilentlyContinue
    $script:LogFile = "$outDir\backup_$stamp.log"
    $dismLog = "$outDir\dism_backup_$stamp.log"
    $staged  = ($stageDir -ne $outDir)
    $ok      = $false
    $start   = Get-Date

    Write-Log "=== Backup gestartet: $($env:COMPUTERNAME) / $names -> $outDir ===" Cyan
    if ($staged) { Write-Log "Zwischenlager: $stageDir" }
    Write-Log "Modus: $(if ($fast) { 'Schnell (/Compress:fast)' } else { 'Normal (/Compress:max)' })$(if ($useEsd) { ' + stark komprimiert (ESD)' })"
    foreach ($it in $items) { foreach ($x in $it.ExclFull) { Write-Log "NICHT im Backup (vom Benutzer ausgeschlossen): $x" Yellow } }
    foreach ($it in $items) { foreach ($x in $it.CloudFull) { Write-Log "NICHT im Backup (Cloud-Ordner, liegt in der Cloud): $x" } }
    if ($skipAv) { Set-DefenderSkip $true @($outDir, $(if ($staged) { $stageDir })) }
    Set-UsbSuspend $true
    try {
        if ($staged -and (Test-Path -LiteralPath $stageDir)) { Remove-Item -LiteralPath $stageDir -Recurse -Force }
        $info = "PC=$($env:COMPUTERNAME)`r`nDATUM=$stamp`r`n"
        foreach ($it in $items) {
            $expanded = Backup-OneVolume -Letter $it.Letter -Base $it.Base -OutDir $outDir -StageDir $stageDir -TargetLetter $T `
                            -UseEsd $useEsd -Fat32 $isFat32 -IsSystem $it.IsSystem -DismLog $dismLog -Stamp $stamp `
                            -Compress $compress -Extra $it.Excl |
                        Select-Object -Last 1
            if ($it.Base -eq 'image') {
                # Wie gross muss die Ziel-Festplatte fuer Windows mindestens sein?
                $needGB = [int][math]::Ceiling($expanded / 1GB) + 5
                Write-Log "Ausgepackt ca. $(Format-GB $expanded) -> Windows-Partition braucht mind. $needGB GB"
                $info = "NEEDGB=$needGB`r`n" + $info
            } else {
                # Zusatz-Laufwerk: Buchstabe;Name;Platzbedarf GB;Originalgroesse GB;Dateiname
                $label = ($it.Vol.FileSystemLabel -replace '[^A-Za-z0-9 _-]', '').Trim()
                if (-not $label) { $label = "Daten $($it.Letter)" }
                if ($label.Length -gt 32) { $label = $label.Substring(0, 32) }
                $need = [int][math]::Ceiling($expanded / 1GB * 1.1) + 1
                $size = [int][math]::Ceiling($it.Vol.Size / 1GB)
                $info += "VOL=$($it.Letter);$label;$need;$size;$($it.Base)`r`n"
            }
        }

        # Restore-Script + Anleitung + Tool mit aufs Ziel kopieren
        [IO.File]::WriteAllText("$outDir\info.txt", $info, [Text.Encoding]::ASCII)
        Save-ToolFiles "$drive\" @('Restore.cmd', 'LIESMICH.md')
        Save-ToolFiles "$drive\Backup-Script" $script:AllTools
        $ok = $true
    }
    catch {
        Write-Log "FEHLER: $($_.Exception.Message)" Red
    }
    finally {
        if ($staged -and (Test-Path -LiteralPath $stageDir)) { Remove-Item -LiteralPath $stageDir -Recurse -Force -ErrorAction SilentlyContinue }
        Set-DefenderSkip $false
        Set-UsbSuspend $false
        if (-not $ok) {
            Get-ChildItem -LiteralPath $outDir -File -ErrorAction SilentlyContinue | Where-Object Name -match '^(image|data_)' |
                Remove-Item -Force -ErrorAction SilentlyContinue
        }
    }

    $dur = (Get-Date) - $start
    if ($ok) {
        $size = (Get-ChildItem -LiteralPath $outDir -File | Where-Object Name -match '^(image|data_)' | Measure-Object Length -Sum).Sum
        Write-Log ("=== Backup FERTIG in {0:hh\:mm\:ss}. Groesse: {1} ===" -f $dur, (Format-GB $size)) Green
    } else {
        Write-Log '=== Backup FEHLGESCHLAGEN (unvollstaendiges Image wurde geloescht) ===' Red
    }
    Write-Host "Log: $script:LogFile"
    $script:LogFile = $null
}

function Test-Backup {
    $target = Select-TargetDrive
    if (-not $target) { return }
    $dir = "$($target.DriveLetter):\$BackupFolderName"
    $bases = @('image')
    if (Test-Path -LiteralPath "$dir\info.txt") {
        foreach ($l in Get-Content -LiteralPath "$dir\info.txt") {
            if ($l -match '^VOL=([^;]+);[^;]*;[^;]*;[^;]*;(.+)$') { $bases += $Matches[2].Trim() }
        }
    }
    $allOk = $true
    foreach ($b in $bases) {
        $f = @("$dir\$b.esd", "$dir\$b.wim", "$dir\$b.swm") | Where-Object { Test-Path -LiteralPath $_ } | Select-Object -First 1
        if (-not $f) {
            if ($b -eq 'image') { Write-Host "Kein Backup in $dir gefunden." -ForegroundColor Red; return }
            Write-Host "FEHLT: $b (esd/wim/swm)" -ForegroundColor Red; $allOk = $false; continue
        }
        Write-Host ''
        Write-Host "Pruefe $(Split-Path $f -Leaf) ..." -ForegroundColor Cyan
        & dism.exe /Get-WimInfo /WimFile:"$f" /Index:1
        if ($LASTEXITCODE -ne 0) { Write-Host "$(Split-Path $f -Leaf) ist BESCHAEDIGT oder unvollstaendig!" -ForegroundColor Red; $allOk = $false }
    }
    if ($allOk) { Write-Host 'Alle Images sind lesbar und in Ordnung.' -ForegroundColor Green }
}

function Get-WinREImage([string]$Dest) {
    # Kopiert die Windows-Wiederherstellungsumgebung (winre.wim) dieses PCs nach $Dest
    $local = "$env:SystemRoot\System32\Recovery\Winre.wim"
    if (Test-Path -LiteralPath $local) { Copy-Item -LiteralPath $local $Dest -Force; return }

    $info = (& reagentc.exe /info) -join "`n"
    if ($info -notmatch '(?i)harddisk(\d+)\\partition(\d+)(\\[^\s]+)') {
        throw 'Windows-Wiederherstellungsumgebung (WinRE) nicht gefunden/deaktiviert. Pruefen mit: reagentc /info'
    }
    $diskNo = [int]$Matches[1]; $partNo = [int]$Matches[2]; $subPath = $Matches[3]
    $part   = Get-Partition -DiskNumber $diskNo -PartitionNumber $partNo
    $used   = @((Get-Volume | Where-Object DriveLetter).DriveLetter | ForEach-Object { [string]$_ })
    $free   = [char[]](82..90 + 72..81) | ForEach-Object { [string]$_ } | Where-Object { $_ -notin $used } | Select-Object -First 1
    if (-not $free) { throw 'Kein freier Laufwerksbuchstabe.' }
    try {
        Add-PartitionAccessPath -InputObject $part -AccessPath "${free}:\"
        Copy-Item -LiteralPath ("${free}:" + $subPath + "\winre.wim") $Dest -Force
    } finally {
        Remove-PartitionAccessPath -InputObject $part -AccessPath "${free}:\" -ErrorAction SilentlyContinue
    }
}

function Get-WinRE([string]$Dest) {
    Get-WinREImage $Dest
    # winre.wim ist versteckt/System - Kopie wieder auf "normal" setzen
    if (-not [IO.File]::Exists($Dest)) { throw "WinRE konnte nicht kopiert werden ($Dest fehlt)." }
    [IO.File]::SetAttributes($Dest, [IO.FileAttributes]::Normal)
}

function New-BootBcd([string]$bcd) {
    # Erstellt eine BCD-Datei, die boot.wim (WinRE) als RAM-Disk startet
    Remove-Item -LiteralPath $bcd -Force -ErrorAction SilentlyContinue
    $bcdRun = {
        $o = & bcdedit.exe /store $bcd @args
        if ($LASTEXITCODE -ne 0) { throw "bcdedit $args fehlgeschlagen: $o" }
        $o
    }
    $o = & bcdedit.exe /createstore $bcd
    if ($LASTEXITCODE -ne 0) { throw "bcdedit /createstore fehlgeschlagen: $o" }
    & $bcdRun /create '{ramdiskoptions}' /d 'Ramdisk' | Out-Null
    & $bcdRun /set '{ramdiskoptions}' ramdisksdidevice boot | Out-Null
    & $bcdRun /set '{ramdiskoptions}' ramdisksdipath '\boot\boot.sdi' | Out-Null
    $out = & $bcdRun /create /d 'System-Restore' /application osloader
    if ("$out" -notmatch '\{[0-9a-fA-F-]{36}\}') { throw "BCD-Eintrag konnte nicht erstellt werden: $out" }
    $id = $Matches[0]
    $dev = 'ramdisk=[boot]\sources\boot.wim,{ramdiskoptions}'
    foreach ($kv in @(
            @('device', $dev), @('osdevice', $dev),
            @('path', '\windows\system32\winload.efi'), @('systemroot', '\windows'),
            @('winpe', 'yes'), @('detecthal', 'yes'))) {
        & $bcdRun /set $id $kv[0] $kv[1] | Out-Null
    }
    & $bcdRun /create '{bootmgr}' /d 'Windows Boot Manager' | Out-Null
    & $bcdRun /set '{bootmgr}' device boot | Out-Null
    & $bcdRun /set '{bootmgr}' default $id | Out-Null
    & $bcdRun /set '{bootmgr}' displayorder $id | Out-Null
    & $bcdRun /set '{bootmgr}' timeout 0 | Out-Null
}

function Add-RestoreMenu([string]$Wim, [string]$Work) {
    # Baut das Restore-Menue in boot.wim ein: beim Booten startet es automatisch
    # (statt Problembehandlung -> Erweiterte Optionen -> Eingabeaufforderung).
    $mnt = Join-Path $Work 'mnt'
    [void][IO.Directory]::CreateDirectory($mnt)
    & dism.exe /Cleanup-Wim | Out-Null   # Reste frueherer Abbrueche
    $o = & dism.exe /Mount-Image /ImageFile:"$Wim" /Index:1 /MountDir:"$mnt"
    if ($LASTEXITCODE -ne 0) { throw "boot.wim konnte nicht geoeffnet werden:`n$($o -join "`n")" }
    $ok = $false
    try {
        $sys = "$mnt\Windows\System32"
        foreach ($n in 'Restore.cmd', 'RestoreMenu.cmd') {
            if (-not $script:ToolFiles.ContainsKey($n)) { throw "$n fehlt neben dem Script." }
            [IO.File]::WriteAllBytes("$sys\$n", $script:ToolFiles[$n])
        }
        $ini = "$sys\winpeshl.ini"
        if (Test-Path -LiteralPath $ini) {
            # Datei gehoert TrustedInstaller -> Besitz uebernehmen, damit sie ersetzt werden kann
            & takeown.exe /F "$ini" /A | Out-Null
            & icacls.exe "$ini" /grant '*S-1-5-32-544:F' | Out-Null
            [IO.File]::SetAttributes($ini, [IO.FileAttributes]::Normal)
        }
        $iniText = "[LaunchApps]`r`nX:\Windows\System32\wpeinit.exe`r`nX:\Windows\System32\cmd.exe, /c X:\Windows\System32\RestoreMenu.cmd`r`n"
        [IO.File]::WriteAllText($ini, $iniText, [Text.Encoding]::ASCII)
        $ok = $true
    } finally {
        if ($ok) {
            $o = & dism.exe /Unmount-Image /MountDir:"$mnt" /Commit
            if ($LASTEXITCODE -ne 0) {
                & dism.exe /Unmount-Image /MountDir:"$mnt" /Discard | Out-Null
                throw "boot.wim konnte nicht gespeichert werden:`n$($o -join "`n")"
            }
        } else {
            & dism.exe /Unmount-Image /MountDir:"$mnt" /Discard | Out-Null
        }
    }
}

function Clear-BootWork([string]$Work) {
    # Raeumt Reste eines abgebrochenen Laufs weg. Ein noch eingehaengtes boot.wim sperrt den Ordner
    # ("Zugriff verweigert") - deshalb zuerst aushaengen, dann loeschen.
    if (-not (Test-Path -LiteralPath $Work)) { return $true }
    $mnt = Join-Path $Work 'mnt'
    if (Test-Path -LiteralPath $mnt) {
        Write-Host 'Raeume Reste eines abgebrochenen Laufs auf ...'
        & dism.exe /Unmount-Image /MountDir:"$mnt" /Discard | Out-Null
    }
    & dism.exe /Cleanup-Wim | Out-Null
    try {
        Remove-Item -LiteralPath $Work -Recurse -Force -ErrorAction Stop
        return $true
    } catch {
        Write-Host "FEHLER: Arbeitsordner $Work ist noch gesperrt ($($_.Exception.Message))." -ForegroundColor Red
        Write-Host 'Loesung: PC neu starten und den Menuepunkt nochmal waehlen.' -ForegroundColor Yellow
        return $false
    }
}

function New-BootWim([string]$Work) {
    # WinRE dieses PCs holen und das Restore-Menue einbauen. Gibt den Pfad zur fertigen boot.wim zurueck.
    $wim = Join-Path $Work 'boot.wim'
    Write-Host '      Kopiere Wiederherstellungsumgebung (WinRE) ...'
    Get-WinRE $wim | Out-Null
    Write-Host '      Baue Restore-Menue ein (1-3 Min.) ...'
    Add-RestoreMenu $wim $Work | Out-Null
    Write-Host "      OK ($(Format-GB ([IO.FileInfo]$wim).Length))"
    return $wim
}

function Install-BootFiles([string]$b, [string]$d, [string]$wim, [string]$Work) {
    # Schreibt Boot-Dateien + BCD auf den BOOT-Bereich und das Tool auf beide Bereiche
    foreach ($dir in "$b\EFI\Boot", "$b\EFI\Microsoft\Boot", "$b\boot", "$b\sources") {
        [void][IO.Directory]::CreateDirectory($dir)
    }
    Copy-Item -LiteralPath "$env:SystemRoot\Boot\EFI\bootmgfw.efi" "$b\EFI\Boot\bootx64.efi" -Force
    Copy-Item -LiteralPath "$env:SystemRoot\Boot\DVD\EFI\boot.sdi" "$b\boot\boot.sdi" -Force
    if (Test-Path -LiteralPath "$env:SystemRoot\Boot\Fonts") {
        # Inhalt kopieren (nicht den Ordner), sonst entsteht beim Aktualisieren Fonts\Fonts
        [void][IO.Directory]::CreateDirectory("$b\EFI\Microsoft\Boot\Fonts")
        Copy-Item -Path "$env:SystemRoot\Boot\Fonts\*" "$b\EFI\Microsoft\Boot\Fonts\" -Force -ErrorAction SilentlyContinue
    }
    $dst = "$b\sources\boot.wim"
    if (Test-Path -LiteralPath $dst) { [IO.File]::SetAttributes($dst, [IO.FileAttributes]::Normal) }
    Copy-Item -LiteralPath $wim $dst -Force

    $bcd = Join-Path $Work 'BCD'
    New-BootBcd $bcd
    $bcdDst = "$b\EFI\Microsoft\Boot\BCD"
    if (Test-Path -LiteralPath $bcdDst) { [IO.File]::SetAttributes($bcdDst, [IO.FileAttributes]::Normal) }
    Copy-Item -LiteralPath $bcd $bcdDst -Force

    Save-ToolFiles "$b\" @('Restore.cmd', 'LIESMICH.md')
    Save-ToolFiles "$d\" @('Restore.cmd', 'LIESMICH.md')
    Save-ToolFiles "$d\Backup-Script" $script:AllTools
}

function Update-BootStick {
    # Erneuert nur den BOOT-Bereich + Tool-Dateien. Das Backup auf BACKUP bleibt erhalten.
    $boots = @(Get-Volume | Where-Object { $_.FileSystemLabel -eq 'BOOT' -and $_.DriveLetter })
    if ($boots.Count -ne 1) {
        Write-Host 'Genau EIN Boot-Stick (Bereich BOOT) muss angeschlossen sein.' -ForegroundColor Red; return
    }
    $b = "$($boots[0].DriveLetter):"
    $diskNo = (Get-Partition -DriveLetter $boots[0].DriveLetter).DiskNumber
    $data = Get-Partition -DiskNumber $diskNo | Where-Object { $_.DriveLetter -and $_.DriveLetter -ne [char]0 } |
            Get-Volume | Where-Object FileSystemLabel -eq 'BACKUP' | Select-Object -First 1
    if (-not $data) { Write-Host 'Bereich BACKUP auf dem Stick nicht gefunden.' -ForegroundColor Red; return }
    $d = "$($data.DriveLetter):"
    Write-Host "Boot-Stick gefunden: BOOT = $b, BACKUP = $d. Das Backup bleibt erhalten."
    if (-not (Confirm-Yes 'Boot-Bereich und Tool-Dateien erneuern?')) { return }

    $work = Join-Path $env:TEMP 'SystemBackup_boot'
    if (-not (Clear-BootWork $work)) { return }
    New-Item -ItemType Directory -Path $work -Force | Out-Null
    try {
        Write-Host '[1/2] Erstelle Boot-Image ...'
        $wim = New-BootWim $work
        Write-Host '[2/2] Schreibe Boot-Dateien und Tool auf den Stick ...'
        Install-BootFiles $b $d $wim $work
        Write-Host 'Boot-Stick AKTUALISIERT.' -ForegroundColor Green
    }
    catch { Write-Host "FEHLER: $($_.Exception.Message)" -ForegroundColor Red }
    finally { Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue }
}

function Export-Drivers {
    # Speichert die (Fremd-)Treiber DIESES PCs nach <Laufwerk>:\Treiber\<Hersteller_Modell>.
    # Am besten auf dem ZIEL-PC ausfuehren (falls dort noch Windows laeuft) oder auf einem baugleichen PC.
    # Restore.cmd laesst beim Restore den passenden Unterordner aus \Treiber waehlen.
    Write-Host ''
    Write-Host 'Speichert die Treiber DIESES PCs (WLAN, Chipsatz, Festplatten-Controller ...) auf den Stick.'
    Write-Host 'Sinnvoll auf dem ZIEL-PC bzw. einem baugleichen PC - beim Restore waehlt man dann diesen Ordner aus.'
    $target = Select-TargetDrive
    if (-not $target) { return }
    # Ordner nach Geraetemodell benennen (nicht nach PC-Name: nach einem Restore haben alte und neue PCs denselben Namen)
    $model = ''
    try {
        $cs = Get-CimInstance Win32_ComputerSystem
        $model = ("$($cs.Manufacturer) $($cs.Model)" -replace '[^A-Za-z0-9 _.-]', '').Trim() -replace '\s+', '_'
    } catch { }
    if (-not $model -or $model -match '^(System_manufacturer|To_be_filled|Default_string)') { $model = $env:COMPUTERNAME }
    if ($model.Length -gt 60) { $model = $model.Substring(0, 60) }
    $dest = "$($target.DriveLetter):\Treiber\$model"
    Write-Host "Geraet: $model"
    if (Test-Path -LiteralPath $dest) {
        if (-not (Confirm-Yes "Fuer dieses Geraet gibt es schon Treiber in $dest. Ersetzen?")) { return }
        Remove-Item -LiteralPath $dest -Recurse -Force
    } elseif (-not (Confirm-Yes "Treiber nach $dest speichern?")) { return }
    [void][IO.Directory]::CreateDirectory($dest)
    # Nur den Zielordner (nicht PowerShell selbst!) waehrend des Exports vom Virenscan ausnehmen
    $skipAv = Confirm-Yes 'Zielordner waehrend des Exports vom Virenscan ausnehmen (schneller, danach automatisch wieder aus)?'
    if ($skipAv) { Set-DefenderSkip $true @($dest) $false }
    Write-Host 'Exportiere Treiber (1-5 Min.) ...'
    try { $list = @(Export-WindowsDriver -Online -Destination $dest) }
    finally { if ($skipAv) { Set-DefenderSkip $false } }
    $size = (Get-ChildItem -LiteralPath $dest -Recurse -File | Measure-Object Length -Sum).Sum
    Write-Host ("FERTIG: {0} Treiber, {1} in {2}" -f $list.Count, (Format-GB $size), $dest) -ForegroundColor Green
}

function Get-DriverProblems {
    # Geraete ohne (richtigen) Treiber + Grafik mit Ersatztreiber (dann geht z.B. die Helligkeit nicht)
    $bad = @(Get-PnpDevice -PresentOnly -ErrorAction SilentlyContinue | Where-Object { $_.Status -in 'Error', 'Degraded', 'Unknown' })
    $basic = @(Get-PnpDevice -PresentOnly -Class Display -ErrorAction SilentlyContinue |
               Where-Object { $_.FriendlyName -match 'Basic Display|Basic Render|Standard-VGA|Standard VGA' })
    return @($bad + $basic | Sort-Object InstanceId -Unique)
}

function Show-DriverProblems {
    $p = @(Get-DriverProblems)
    if (-not $p) { Write-Host 'Alle Geraete haben einen Treiber.' -ForegroundColor Green; return 0 }
    Write-Host "$($p.Count) Geraet(e) ohne passenden Treiber:" -ForegroundColor Yellow
    foreach ($d in $p) {
        $name = if ($d.FriendlyName) { $d.FriendlyName } else { $d.InstanceId }
        '  [{0,-12}] {1}' -f $d.Class, $name | Write-Host
    }
    return $p.Count
}

function Install-WUDrivers {
    # Sucht Treiber ueber Windows Update (auch "optionale" Treiber) und installiert sie nach Rueckfrage
    Write-Host 'Suche Treiber bei Windows Update (1-5 Min., braucht Internet) ...'
    $session  = New-Object -ComObject Microsoft.Update.Session
    $searcher = $session.CreateUpdateSearcher()
    $result   = $searcher.Search("IsInstalled=0 and Type='Driver' and IsHidden=0")
    $found = @($result.Updates)
    if (-not $found) { Write-Host 'Windows Update hat keine weiteren Treiber fuer diesen PC.' -ForegroundColor Yellow; return $false }
    Write-Host "Gefunden ($($found.Count)):"
    foreach ($u in $found) { Write-Host "  - $($u.Title)" }
    if (-not (Confirm-Yes 'Diese Treiber installieren?')) { return $false }

    $coll = New-Object -ComObject Microsoft.Update.UpdateColl
    foreach ($u in $found) { if (-not $u.EulaAccepted) { $u.AcceptEula() }; [void]$coll.Add($u) }
    Write-Host 'Lade herunter ...'
    $dl = $session.CreateUpdateDownloader(); $dl.Updates = $coll; [void]$dl.Download()
    Write-Host 'Installiere ...'
    $inst = $session.CreateUpdateInstaller(); $inst.Updates = $coll
    $r = $inst.Install()
    for ($i = 0; $i -lt $coll.Count; $i++) {
        $code = $r.GetUpdateResult($i).ResultCode   # 2 = OK, 3 = OK mit Fehlern, 4 = Fehler
        $txt = switch ($code) { 2 { 'OK' } 3 { 'teilweise' } default { "FEHLER ($code)" } }
        Write-Host "  $txt  $($coll.Item($i).Title)"
    }
    return [bool]$r.RebootRequired
}

function Repair-Drivers {
    Write-Host ''
    Write-Host 'Prueft, welche Geraete keinen passenden Treiber haben (z.B. Grafik -> Helligkeit, Audio)'
    Write-Host 'und installiert fehlende Treiber ueber Windows Update und/oder aus einem Ordner \Treiber.'
    Write-Host ''
    [void](Show-DriverProblems)
    $reboot = $false

    # 1) Windows Update
    Write-Host ''
    if (Confirm-Yes 'Bei Windows Update nach Treibern suchen?') {
        try { $reboot = Install-WUDrivers }
        catch { Write-Host "Windows Update hat nicht geklappt: $($_.Exception.Message)  (Internet verbunden?)" -ForegroundColor Red }
    }

    # 2) Treiber-Ordner auf Stick/Festplatte (von Menuepunkt 4 oder vom Hersteller heruntergeladen)
    $dirs = @(Get-PSDrive -PSProvider FileSystem | ForEach-Object { "$($_.Root)Treiber" } | Where-Object { Test-Path -LiteralPath $_ })
    foreach ($dir in $dirs) {
        Write-Host ''
        Write-Host "Treiber-Ordner $dir :" -ForegroundColor Cyan
        # Nicht blind alles installieren: sonst landen Treiber fremder Geraete auf diesem PC
        $subs = @(Get-ChildItem -LiteralPath $dir -Directory -ErrorAction SilentlyContinue)
        $paths = @()
        if ($subs.Count -gt 0) {
            for ($i = 0; $i -lt $subs.Count; $i++) { Write-Host ("  {0} = {1}" -f ($i + 1), $subs[$i].Name) }
            if ($subs.Count -gt 1) { Write-Host '  A = alle' }
            Write-Host '  0 = keinen (ueberspringen)'
            $sel = (Read-Host 'Welchen Ordner installieren').Trim()
            if ($sel -match '^[Aa]$' -and $subs.Count -gt 1) { $paths = @($dir) }
            elseif ($sel -match '^\d+$' -and [int]$sel -ge 1 -and [int]$sel -le $subs.Count) { $paths = @($subs[[int]$sel - 1].FullName) }
        } elseif (Confirm-Yes "Treiber aus $dir installieren?") { $paths = @($dir) }
        foreach ($pth in $paths) {
            Write-Host "Installiere $pth (kann einige Minuten dauern) ..."
            & pnputil.exe /add-driver "$pth\*.inf" /subdirs /install | Out-Null
            Write-Host "Fertig (pnputil Code $LASTEXITCODE)."
            if ($LASTEXITCODE -eq 3010) { $reboot = $true }
        }
    }

    # 3) Geraete neu erkennen und Ergebnis zeigen
    & pnputil.exe /scan-devices | Out-Null
    Start-Sleep -Seconds 3
    Write-Host ''
    Write-Host 'Ergebnis:' -ForegroundColor Cyan
    $left = Show-DriverProblems
    if ($reboot) { Write-Host 'Bitte den PC NEU STARTEN, damit alle Treiber aktiv werden.' -ForegroundColor Yellow }
    if ($left -gt 0) {
        Write-Host 'Fuer die restlichen Geraete: Treiber auf der Support-Seite des Herstellers (Modell steht unten am Geraet)'
        Write-Host 'herunterladen und installieren - oder entpackt in einen Ordner \Treiber auf dem Stick legen und diesen Punkt wiederholen.'
    }
}

function New-BootStick {
    Write-Host ''
    Write-Host 'Erstellt einen bootfaehigen Restore-Stick aus der Wiederherstellungsumgebung dieses PCs.'
    Write-Host 'Der Stick bekommt 2 Bereiche: BOOT (2 GB, zum Starten) und BACKUP (Rest, fuer das Image).'
    Write-Host 'ACHTUNG: Der gewaehlte Stick wird KOMPLETT GELOESCHT!' -ForegroundColor Yellow

    $disks = @(Get-Disk | Where-Object { $_.BusType -eq 'USB' -and -not $_.IsSystem -and -not $_.IsBoot } | Sort-Object Number)
    if (-not $disks) { Write-Host 'Kein USB-Laufwerk gefunden.' -ForegroundColor Red; return }
    Write-Host ''
    foreach ($d in $disks) { '  Disk {0}:  {1,-30} {2}' -f $d.Number, $d.FriendlyName, (Format-GB $d.Size) | Write-Host }
    $no = (Read-Host 'Disk-Nummer des Sticks').Trim()
    $disk = $disks | Where-Object { [string]$_.Number -eq $no } | Select-Object -First 1
    if (-not $disk) { Write-Host "Ungueltige Auswahl: '$no'." -ForegroundColor Red; return }
    if ($disk.Size -lt 3.5GB) { Write-Host 'Stick zu klein (mind. 4 GB, besser 32-64 GB).' -ForegroundColor Red; return }
    $ans = (Read-Host "Disk $no ($($disk.FriendlyName)) wirklich loeschen? JA eintippen").Trim()
    if ($ans -ne 'ja') { Write-Host 'Abgebrochen (nicht JA eingegeben).' -ForegroundColor Yellow; return }

    # Laeuft das Script selbst von diesem Stick?
    $selfOnStick = $false
    try {
        $selfLetter = (Split-Path -Qualifier $PSScriptRoot).TrimEnd(':')
        $selfDisk = (Get-Partition -DriveLetter $selfLetter -ErrorAction Stop).DiskNumber
        $selfOnStick = ($selfDisk -eq $disk.Number)
    } catch { }
    if ($selfOnStick) {
        Write-Host 'Hinweis: Das Script liegt auf diesem Stick. Es ist im Speicher gesichert und wird danach wieder auf BACKUP kopiert.' -ForegroundColor Yellow
    }

    $work = Join-Path $env:TEMP 'SystemBackup_boot'
    if (-not (Clear-BootWork $work)) { return }
    New-Item -ItemType Directory -Path $work -Force | Out-Null
    try {
        # 1) WinRE holen (vor dem Loeschen, falls es schiefgeht)
        Write-Host '[1/4] Erstelle Boot-Image mit Restore-Menue ...'
        $wim = New-BootWim $work

        # 2) Stick partitionieren (diskpart), danach mit PowerShell formatieren
        Write-Host '[2/4] Loesche und partitioniere Stick ...'
        $dpFile = Join-Path $work 'dp.txt'
        @"
select disk $($disk.Number)
clean
convert mbr
create partition primary size=2048
active
create partition primary
exit
"@ | Set-Content -Path $dpFile -Encoding ASCII
        $dpOut = & diskpart.exe /s $dpFile
        if ($LASTEXITCODE -ne 0) { throw "diskpart fehlgeschlagen:`n$($dpOut -join "`n")" }
        Start-Sleep -Seconds 3
        Update-HostStorageCache

        $parts = @(Get-Partition -DiskNumber $disk.Number | Sort-Object PartitionNumber)
        if ($parts.Count -lt 2) { throw 'Partitionen wurden nicht erstellt. Stick neu einstecken und nochmal versuchen.' }

        Write-Host '[3/4] Formatiere BOOT (FAT32) und BACKUP (exFAT) ...'
        $parts[0] | Format-Volume -FileSystem FAT32 -NewFileSystemLabel 'BOOT'   -Confirm:$false | Out-Null
        $parts[1] | Format-Volume -FileSystem exFAT -NewFileSystemLabel 'BACKUP' -Confirm:$false | Out-Null
        foreach ($pt in $parts[0..1]) {
            $cur = Get-Partition -DiskNumber $disk.Number -PartitionNumber $pt.PartitionNumber
            if (-not $cur.DriveLetter -or $cur.DriveLetter -eq [char]0) { $cur | Add-PartitionAccessPath -AssignDriveLetter }
        }
        Start-Sleep -Seconds 2
        $bootLetter = (Get-Partition -DiskNumber $disk.Number -PartitionNumber $parts[0].PartitionNumber).DriveLetter
        $dataLetter = (Get-Partition -DiskNumber $disk.Number -PartitionNumber $parts[1].PartitionNumber).DriveLetter
        if (-not $bootLetter -or -not $dataLetter -or $bootLetter -eq [char]0 -or $dataLetter -eq [char]0) {
            throw 'Stick-Bereiche haben keinen Laufwerksbuchstaben bekommen. Stick neu einstecken und nochmal versuchen.'
        }
        $b = "${bootLetter}:"
        $d = "${dataLetter}:"

        # 4) Boot-Dateien, Boot-Konfiguration (BCD) und Tool auf den Stick
        Write-Host '[4/4] Kopiere Boot-Dateien (ca. 1 GB) und Tool ...'
        Install-BootFiles $b $d $wim $work

        Write-Host ''
        Write-Host "Boot-Stick FERTIG.  BOOT = $b   BACKUP = $d" -ForegroundColor Green
        Write-Host "Das Tool liegt jetzt auch unter $d\Backup-Script."
        Write-Host "Jetzt mit Menuepunkt 1 das Backup auf $d (BACKUP) erstellen."
    }
    catch {
        Write-Host "FEHLER: $($_.Exception.Message)" -ForegroundColor Red
    }
    finally {
        Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
    }
}

function Show-BackupStatus {
    # Zeigt im Menue, welche Backups auf angeschlossenen Laufwerken liegen
    foreach ($v in @(Get-Volume | Where-Object { $_.DriveLetter } | Sort-Object DriveLetter)) {
        $info = "$($v.DriveLetter):\$BackupFolderName\info.txt"
        if (-not (Test-Path -LiteralPath $info)) { continue }
        $kv = @{}
        foreach ($l in Get-Content -LiteralPath $info -ErrorAction SilentlyContinue) { if ($l -match '^(\w+)=(.*)$') { $kv[$Matches[1]] = $Matches[2] } }
        $extra = @(Get-Content -LiteralPath $info | Where-Object { $_ -like 'VOL=*' } | ForEach-Object { ($_ -split '[=;]')[1] + ':' })
        $laufw = (@('C:') + $extra) -join ' '
        $datum = $kv['DATUM'] -replace '^(\d{4})-(\d\d)-(\d\d)_(\d\d)(\d\d)$', '$3.$2.$1 $4:$5'
        Write-Host ("  Backup gefunden auf {0}: vom {1}, PC {2}, Laufwerke {3}" -f $v.DriveLetter, $datum, $kv['PC'], $laufw) -ForegroundColor Green
    }
}

# Ausnahme im Virenscanner von einem hart abgebrochenen Backup wieder entfernen
Set-DefenderSkip $false
Set-UsbSuspend $false

# ---- Hauptmenue ----
while ($true) {
    Write-Host ''
    Write-Host '==============================================' -ForegroundColor Cyan
    Write-Host '   SYSTEM-BACKUP  -  PC sichern und umziehen  ' -ForegroundColor Cyan
    Write-Host '==============================================' -ForegroundColor Cyan
    try { Show-BackupStatus } catch { }
    Write-Host ''
    Write-Host ' VORBEREITEN' -ForegroundColor Yellow
    Write-Host '   0  Boot-Stick erstellen          einmalig, LOESCHT den Stick'
    Write-Host '   3  Boot-Stick aktualisieren      nach einem Tool-Update, Backup bleibt'
    Write-Host ''
    Write-Host ' SICHERN  (auf dem alten PC)' -ForegroundColor Yellow
    Write-Host '   1  Backup erstellen              C: + auf Wunsch weitere Laufwerke'
    Write-Host '   2  Backup pruefen                ist das Image lesbar?'
    Write-Host ''
    Write-Host ' TREIBER' -ForegroundColor Yellow
    Write-Host '   4  Treiber dieses PCs speichern  auf dem ZIEL-PC, VOR dem Restore'
    Write-Host '   5  Fehlende Treiber installieren auf dem neuen PC, NACH dem Restore'
    Write-Host ''
    Write-Host '   6  Beenden'
    Write-Host ''
    Write-Host ' Wiederherstellen: Vom Boot-Stick starten, das Menue erscheint von selbst.' -ForegroundColor DarkGray
    Write-Host ' Waehrend etwas laeuft NICHT ins Fenster klicken.' -ForegroundColor DarkGray
    $choice = (Read-Host 'Auswahl (0-6)').Trim()
    try {
        switch ($choice) {
            '0' { New-BootStick }
            '1' { Start-SystemBackup }
            '2' { Test-Backup }
            '3' { Update-BootStick }
            '4' { Export-Drivers }
            '5' { Repair-Drivers }
            '6' { exit }
            default { Write-Host 'Bitte eine Zahl von 0 bis 6 eingeben.' -ForegroundColor Yellow }
        }
    } catch {
        Write-Host "Unerwarteter FEHLER: $($_.Exception.Message)" -ForegroundColor Red
    }
}
