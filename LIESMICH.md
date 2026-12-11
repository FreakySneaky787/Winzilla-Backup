# System-Backup (einfach) – Anleitung

Sichert das komplette Windows-Laufwerk **C:** mit Programmen, Benutzern und Einstellungen als komprimiertes Image (`image.wim`) auf einen USB-Stick oder eine externe Festplatte. Auf Wunsch werden **weitere Laufwerke** (D:, E: …) mitgesichert. Das Image kann auf demselben oder einem anderen PC zurückgespielt werden. Dafür werden nur Windows-Bordmittel verwendet (VSS, DISM, diskpart, bcdboot).

## Was man braucht
- **Einen USB-Stick**, der etwa **50 % des belegten Platzes auf C:** fasst (das Script rechnet es vorher genau aus), plus 2 GB. Mehr nicht, das Script macht ihn selbst bootfähig. Es ist kein Media Creation Tool nötig.

## 1. Boot-Stick + Backup erstellen (auf dem alten PC)
1. Stick anschliessen.
2. **`Backup-Starten.bat`** doppelklicken und die Admin-Abfrage mit „Ja“ bestätigen.
3. Menüpunkt **0** wählen („Boot-Stick erstellen“). **Der Stick wird gelöscht!**
   Danach hat er zwei Bereiche: **BOOT** (zum Starten) und **BACKUP** (für das Image).
4. Menüpunkt **1** wählen und als Ziel das Laufwerk **BACKUP** angeben.
   Danach fragt das Skript, ob **weitere Laufwerke** mitgesichert werden sollen. Buchstaben eingeben (z. B. `D` oder `D E`) oder einfach Enter für nur C:.
   Dann folgen zwei Optionen:
   - **Sehr große Dateien suchen (j/n):** Das Skript zeigt Dateien ab 30 GB, z. B. virtuelle Maschinen oder die WSL-Festplatte `ext4.vhdx`, und kann sie **vom Backup ausschließen**. **Achtung:** Ausgeschlossene Dateien fehlen nach einem Restore endgültig. Auf dem PC selbst wird nichts gelöscht.
   - **Modus:** `1` = Normal (kleinstes Image, langsam) oder `2` = **Schnell** (etwa 2–3× schneller, Image ca. 10–20 % größer, ohne starke Komprimierung).
   Auf die Frage **„Stark komprimieren?“** mit `j` antworten, wenn der Platz knapp ist. Das Backup wird dann etwa 25–35 % kleiner (ESD-Format), dauert aber 1–2 Stunden länger. Danach mit `j` bestätigen.
   Reicht der Platz auf dem Ziel nicht für den ganzen Ablauf, bietet das Skript ein **Zwischenlager** an: Das große Image entsteht zuerst auf einem anderen Laufwerk mit genug Platz (z. B. C:) und wird danach verkleinert aufs Ziel geschrieben. Auf dem Ziel muss dann nur Platz für das fertige Backup sein. Das Zwischenlager wird am Ende automatisch gelöscht.
   Ist das Ziel ein anderes Laufwerk mit **FAT32**, z. B. ein neuer Stick, bietet das Skript an, es auf **exFAT** umzuformatieren. Dazu `JA` eintippen. **Dabei wird alles auf dem Laufwerk gelöscht.** Danach funktionieren die starke Komprimierung und grosse Dateien auch dort. Ohne Umformatieren wird das Image in 4-GB-Teile aufgeteilt.
5. Warten. Das dauert **1–3 Stunden**, mit starker Komprimierung länger. Der PC geht in dieser Zeit nicht in den Energiesparmodus. Auf die Frage, ob DISM vom **Virenscan ausgenommen** werden soll, `j` antworten: Das macht das Backup oft um ein Vielfaches schneller. Nur DISM wird ausgenommen, und die Ausnahme wird am Ende automatisch wieder entfernt. Das **USB-Energiesparen** schaltet das Tool während des Backups automatisch aus und danach wieder ein. So wird die USB-Festplatte nicht mittendrin getrennt. **Während es läuft nicht ins Fenster klicken.** Falls doch und es scheinbar stehen bleibt: **Esc** drücken. Am Anfang gibt es lange **keinen Fortschrittsbalken**, weil DISM zuerst alle Dateien durchsucht. Die Laufzeit steht im Fenstertitel und alle 5 Minuten im Fenster. **Nicht abziehen und nicht abbrechen**, bis „Backup FERTIG“ in Grün erscheint.
6. Danach liegen auf dem Laufwerk:
   - `\SystemBackup\image.wim` (stark komprimiert `image.esd`, auf FAT32 `image.swm`, `image2.swm` …), das ist das Backup von C:
   - `\SystemBackup\data_D.wim` usw., die weiteren Laufwerke (falls ausgewählt)
   - `\SystemBackup\info.txt`, darin steht, wie gross die Ziel-Festplatte mindestens sein muss und welche Laufwerke enthalten sind
   - `\SystemBackup\backup_<Datum>.log`, das Protokoll
   - `\Restore.cmd` und `\LIESMICH.md`
7. Optional Menüpunkt **2** wählen, um das Backup zu prüfen.

**Weitere Menüpunkte:**
- **3 = Boot-Stick aktualisieren:** erneuert nur den BOOT-Bereich und die Tool-Dateien. Das Backup bleibt erhalten. Gut nach einem Tool-Update.
- **4 = Treiber speichern:** speichert die Treiber des PCs, auf dem das Tool gerade läuft, nach `\Treiber\<Hersteller_Modell>` auf dem Stick, z. B. `\Treiber\HP_HP_Laptop_17-cn0xxx`. Am besten auf dem **Ziel-PC** ausführen, falls dort noch Windows läuft, oder auf einem baugleichen PC. Beim Restore wird gefragt, welcher Treiber-Ordner zum Ziel-PC passt.

## 2. Wiederherstellen (auf dem neuen PC)
> **ACHTUNG:** Die Ziel-Festplatte wird komplett gelöscht!

1. Den Stick anschliessen.
2. Vom Stick booten (Boot-Menü meist F12, F11, F8 oder ESC). Der PC muss im **UEFI-Modus** starten.
   Falls er nicht startet, im BIOS **Secure Boot** kurz ausschalten.
3. Das **Restore-Menü erscheint automatisch**. **1** wählen.
   (Mit 2 kommt die normale Windows-Wiederherstellung, mit 3 eine Eingabeaufforderung.)
   Sind weitere Laufwerke im Backup, fragt das Script für jedes, ob es mit zurückgespielt werden soll. Sie kommen als **eigene Partitionen auf dieselbe Ziel-Festplatte**: so gross wie im Original, wenn die Festplatte reicht, sonst nur so gross wie nötig.
4. Die Ziel-Festplatte anhand der Nummer wählen. Das Script **verhindert**, dass der Stick mit dem Backup oder eine zu kleine Festplatte gewählt wird.
   Fehlt die Festplatte in der Liste, z. B. bei Intel RST/VMD, **T** eingeben. Dann werden die Treiber aus `\Treiber` geladen.
5. Mit `JA` bestätigen und warten.
6. Das Script aktiviert automatisch die Windows-eigenen Festplatten-Treiber (AHCI, NVMe, Intel RST). Liegen Treiber in `\Treiber`, fragt es, **welchen Ordner** es einbauen soll (Nummer des Ziel-PCs, `0` = keinen). So wandern die Treiber eines anderen Geräts, z. B. eines Surface Books, nicht auf jeden weiteren PC. Menüpunkt 5 fragt genauso.
7. Wenn „Fertig“ erscheint, die Sticks abziehen und eine Taste drücken. Der PC startet neu.

Ohne Boot-Stick geht es auch: Mit einem Windows-Installations-Stick booten, im Setup **Shift + F10** drücken und `E:\Restore.cmd` eingeben (E: durch das Laufwerk BACKUP ersetzen).

Beim ersten Start auf neuer Hardware richtet Windows Treiber ein und startet eventuell 1–2 Mal neu. Das ist normal.

### 3. Fehlende Treiber nachinstallieren (auf dem neuen PC)
Wenn danach z. B. die **Helligkeit nicht einstellbar** ist (fehlender Grafiktreiber) oder **kein Ton** kommt:
1. Mit dem Internet verbinden und den Stick anschliessen.
2. `Backup-Starten.bat` aus `\Backup-Script` auf dem Stick starten und Menüpunkt **5** wählen.
3. Das Tool zeigt alle Geräte ohne passenden Treiber an, sucht die Treiber bei Windows Update (auch die „optionalen“) und installiert sie nach Rückfrage. Liegt ein Ordner `\Treiber` auf dem Stick, kann es auch Treiber von dort installieren.
4. Danach neu starten.

Fehlt dann immer noch ein Treiber, ihn von der Support-Seite des Herstellers laden. Die Modellnummer steht unten am Gerät. Den Treiber entweder direkt installieren oder entpackt nach `\Treiber` auf den Stick legen und Menüpunkt 5 wiederholen.

## Wichtig zu wissen
- **Andere Hardware:** Windows 10/11 kommt meist von selbst klar. Der Restore stellt die Festplatten-Treiber für fremde Hardware automatisch ein. Falls es trotzdem einen Bluescreen gibt (`INACCESSIBLE_BOOT_DEVICE`), im BIOS den SATA-Modus von RAID/Intel RST/VMD auf **AHCI** stellen oder vorher mit Menüpunkt 4 die Treiber des Ziel-PCs speichern. Fehlende Treiber (WLAN, Grafik) danach über Windows Update oder die Herstellerseite installieren.
- **Aktivierung:** Auf einem anderen PC muss Windows eventuell neu aktiviert werden, ebenso manche Programme mit Hardware-Lizenz.
- Gesichert wird C: und alle Laufwerke, die man beim Backup zusätzlich angibt. Die Windows-Wiederherstellungspartition wird nicht übernommen.
- Laufwerke mit **FAT32/exFAT** (z. B. USB-Sticks) können keine Schattenkopie. Sie werden direkt gelesen, dort während des Backups also nichts ändern.
- Die zurückgespielten Laufwerke bekommen beim ersten Start normalerweise wieder ihren alten Buchstaben (D:, E: …). Falls nicht, in der **Datenträgerverwaltung** ändern (Rechtsklick auf Start → Datenträgerverwaltung).
- Die Ziel-Festplatte muss mindestens so gross sein wie der **belegte** Platz auf C: plus die weiteren Laufwerke.
- Das Backup ist **nicht verschlüsselt**, auch wenn auf dem PC BitLocker aktiv war. Den Stick deshalb sicher aufbewahren.
- Nicht ins Image kommen Auslagerungsdatei, Ruhezustandsdatei, Papierkorb, Windows\Temp und der Windows-Update-Download-Cache. **Cloud-Ordner** (OneDrive, SharePoint-Bibliotheken, Dropbox usw.) werden automatisch erkannt und ausgelassen. Ihre Daten liegen in der Cloud und kommen nach der Anmeldung auf dem neuen PC wieder. Dateien, die nur in der Cloud liegen, würden das Backup sonst mit Code 6 abbrechen.

## Fehlersuche
- Backup: `\SystemBackup\backup_<Datum>.log` und `dism_backup_<Datum>.log`
- Restore: `\SystemBackup\restore.log`, `dism_restore.log`, `dism_restore_D.log` (weitere Laufwerke) und `dism_treiber.log`
