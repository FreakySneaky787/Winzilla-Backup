# Winzilla Backup – move Windows from an old PC to a new one

**Version 0.9.2 (pre-release)** · Windows 10 / 11 · free and open source ([MIT](LICENSE))

Copies the complete Windows drive **C:** with all programs, users and settings into a compressed image on a USB stick or external disk, and writes it back onto a new PC. Other drives (D:, E: …) can be included. Only built-in Windows tools are used (VSS, DISM, diskpart, bcdboot) – no extra software.

## Download and start
1. Download **`Winzilla-Backup-0.9.2.zip`** from the [latest release](https://github.com/FreakySneaky787/Winzilla-Backup/releases).
2. Right-click the ZIP → **Properties** → tick **Unblock** → OK (otherwise Windows blocks the scripts), then extract it.
3. Double-click **`Start-Backup.bat`** and confirm the administrator prompt.

## What you need
- **A USB stick or external disk** that holds about **50 % of the used space on C:** plus 2 GB. The tool calculates the exact size before the backup and makes the stick bootable itself – no Media Creation Tool needed.
- The new PC must start in **UEFI mode** (all PCs from about 2015 on).

## Menu

| Option | Where | What it does |
|---|---|---|
| **1** Create boot stick | any PC, once | Makes the stick bootable. **Erases the stick!** It then has two parts: **BOOT** (for starting) and **BACKUP** (for the image). |
| **2** Update boot stick | any PC | Renews the boot part and the tool files after a tool update. The backup is kept. |
| **3** Check before moving | old PC | Checks license, password and company account (also runs automatically before every backup). |
| **4** Create backup | old PC | Saves C: (and other drives if you want) to the stick. |
| **5** Verify backup | any PC | Checks whether the image is readable. |
| **6** Save drivers of this PC | new PC, **before** the restore | Only if Windows still runs on the new PC. Saves its drivers to `\Drivers\<Manufacturer_Model>`. |
| **7** Finish the move | new PC, **after** the restore | Activation, PC name, drivers, removes leftovers of the old PC. |
| **8** Install missing drivers | new PC, after the restore | Windows Update + driver folder on the stick. |
| **0** Exit | | |

Start the tool with **`Start-Backup.bat`** (double-click, confirm the administrator prompt with "Yes"). On the stick it is in `\Backup-Script`.

## Step by step

### 1. On the old PC
1. Connect the stick, start `Start-Backup.bat`, choose **1** (create boot stick). **The stick is erased.**
2. Choose **3** (check before moving) and read the result:
   - **License:** An **OEM** license (came with the PC) stays with the old PC. The new PC activates with its own built-in license – but only if it has the **same edition** (Home/Pro). A **Retail** license can be moved.
   - **Password:** PIN, fingerprint and face sign-in (Windows Hello) **do not work on the new PC** at first. You need your **password** – for a Microsoft account the password of that account. If "Only allow Windows Hello sign-in" is on, the tool offers to turn it off, otherwise the password field is hidden.
   - **Company account:** If the PC is joined to a company (Entra ID / domain), ask your IT before moving. A registered work account only means you have to sign in to Outlook/Teams again.
3. Choose **4** (create backup) and select the **BACKUP** drive as target. The tool then asks:
   - **Other drives:** type letters (e.g. `D` or `D E`) or just Enter for C: only.
   - **Very big files (y/n):** shows files of 30 GB and more (e.g. virtual machines, the WSL disk `ext4.vhdx`) and can **exclude them from the backup**. **Warning:** excluded files are missing after the restore, for good. Nothing is deleted on the PC.
   - **Mode:** `1` = Normal (smallest image, slow) or `2` = **Fast** (about 2–3× faster, image about 10–20 % larger).
   - **Maximum compression (y/n):** only in normal mode. About 25–35 % smaller (ESD format), but takes 1–2 hours longer.
   - **Exclude DISM from virus scanning (y/n):** answer `y` – this often makes the backup many times faster. Only DISM and the backup folders are excluded, and only during the backup.
4. Wait. This takes **1–3 hours**. Meanwhile:
   - the PC does not go to sleep, and USB power saving is turned off so the disk is not disconnected (both are set back afterwards);
   - at first there is **no progress bar** for a long time, because DISM scans all files first. The elapsed time is in the window title and printed every 5 minutes;
   - **do not click into the window** (if you did and it seems stuck: press **Esc**), **do not unplug and do not cancel** until "Backup FINISHED" appears in green.
5. Optional: choose **5** to verify the backup.

**Not in the backup:** page file, hibernation file, recycle bin, temp folders, the Windows Update download cache – and **cloud folders** (OneDrive, SharePoint libraries, Dropbox …). They are detected automatically; their data is in the cloud and comes back when you sign in on the new PC. Files that exist only in the cloud would otherwise make the backup fail with code 6.

### 2. Optional: on the new PC before the restore
If Windows still runs on the new PC: start the tool there and choose **6**. Its drivers are saved to `\Drivers\<Manufacturer_Model>` on the stick (e.g. `\Drivers\Microsoft_Corporation_Surface_Book_3`). During the restore you choose this folder.

### 3. Restore on the new PC
> **WARNING:** The target disk is completely erased!

1. Connect the stick (laptops: connect the power supply too).
2. Boot from the stick (boot menu usually F12, F11, F8 or ESC; Surface: hold **Volume down** and press power). If it does not start, turn off **Secure Boot** in the BIOS for a moment.
3. The **restore menu appears by itself**. Choose **1**.
   (2 = normal Windows recovery, 3 = command prompt.)
   If the backup contains other drives, the tool asks for each whether to restore it. They become **separate partitions on the same target disk**: as big as the original if the disk is big enough, otherwise only as big as needed.
4. If there are drivers in `\Drivers` on the stick, the tool asks **which folder** belongs to this PC (`0` = none), so the drivers of other devices do not end up on every PC. Its **disk drivers** (e.g. Intel RST/VMD) are **loaded right away** – before the disk is chosen – so the disk shows up. All drivers of the folder are added to the restored Windows later, without asking again.
5. Choose the target disk by its number. The tool **prevents** choosing the stick with the backup or a disk that is too small.
   If the disk is still not in the list, type **D** to choose a driver folder and load its disk drivers.
6. Type `YES` and wait (about 30–75 minutes). The tool also enables Windows' own disk drivers (AHCI, NVMe, Intel RST) automatically.
7. At the end a **summary** appears (backup, target disk, extra drives, drivers, duration – also in `restore.log`). Unplug the stick and press a key. The PC restarts. On the first start on new hardware Windows sets up drivers and may restart 1–2 times – that is normal.

Without the boot stick: boot from a Windows installation stick, press **Shift + F10** in setup and type `E:\Restore.cmd` (replace E: with the BACKUP drive).

### 4. On the new PC after the restore
Sign in with your **password** (not the PIN), connect to the internet, connect the stick, start `\Backup-Script\Start-Backup.bat` and choose **7** (finish the move). It goes through:
1. **Activation** – checks it; if the PC has a matching built-in license, it activates Windows with it.
2. **PC name** – the new PC has the same name as the old one; give it a new name.
3. **Drivers** – shows devices without a driver and installs drivers from Windows Update and the `\Drivers` folder.
4. **Programs of the old PC** – lists tools of other manufacturers (e.g. HP software on a Surface, NVIDIA software without an NVIDIA card) and uninstalls the ones you choose.
5. **Leftover devices** – removes devices of the old PC that no longer exist.
6. **Disk space** – if the new disk is bigger, C: can use the whole space.
7. **Sign-in** – reminder to set up the PIN again and to sign in to Outlook, Teams and OneDrive.

If a driver is still missing: download it from the manufacturer's support page (the model is on the bottom of the device), install it, or put it unpacked into `\Drivers` on the stick and choose **8**.

## Good to know
- **Other hardware:** Windows 10/11 usually copes on its own. If there is still a blue screen (`INACCESSIBLE_BOOT_DEVICE`), set the SATA mode in the BIOS from RAID/Intel RST/VMD to **AHCI**, or save the drivers of the target PC with option 6 before the restore.
- **Activation:** besides Windows, some programs with hardware-bound licenses may need to be activated again.
- Backed up are C: and all drives you add. The Windows recovery partition is not copied.
- Drives with **FAT32/exFAT** cannot have a shadow copy. They are read directly – do not change anything on them during the backup.
- Restored extra drives usually get their old letter (D:, E: …). If not, change it in **Disk Management** (right-click Start → Disk Management).
- The target disk must be at least as big as the space that is **used** on C: plus the other drives. The tool tells you before the restore.
- The backup is **not encrypted**, even if BitLocker was on. Keep the stick safe.
- Older sticks with a `\Treiber` folder (German version of the tool) still work.

## Troubleshooting
- Backup: `\SystemBackup\backup_<date>.log` and `dism_backup_<date>.log`
- Restore: `\SystemBackup\restore.log`, `dism_restore.log`, `dism_restore_D.log` (extra drives) and `dism_drivers.log`
- Found a bug? Open an [issue](https://github.com/FreakySneaky787/Winzilla-Backup/issues) and attach the log files.

## Disclaimer
Winzilla Backup erases disks (the boot stick when it is created, the target disk during the restore). Read the warnings, check the disk numbers, and keep the old PC unchanged until the new one runs properly. Use at your own risk – see the [license](LICENSE).

## Changes
See [CHANGELOG.md](CHANGELOG.md).
