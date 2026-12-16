# Changelog

## 0.9.0 – 2026-12-16 (pre-release)

First public release.

### Backup (old PC)
- Complete image of C: (programs, users, settings) via VSS shadow copy and DISM, other drives optional
- Normal, fast and maximum (ESD) compression; FAT32 targets are split into 4 GB parts
- Accurate space estimate (temp files, page file and cloud folders are subtracted); staging on another drive when space is tight
- Cloud sync folders (OneDrive, SharePoint, Dropbox ...) are excluded automatically
- Optional exclusion of very big files (30 GB and more)
- The previous backup is kept until the new one is finished
- No sleep, no USB power saving and optional virus-scanner exclusion during the backup - all set back afterwards
- Check before moving: license, password / Windows Hello, company account, cloud folders

### Boot stick and restore (new PC)
- Creates a bootable stick (BOOT + BACKUP part) from the recovery environment of the PC - no download needed
- Restore menu starts by itself; the backup disk can never be chosen as target
- Drivers on the stick are chosen and loaded before the disk choice (Intel RST/VMD) and added to Windows
- Extra drives become separate partitions; summary at the end
- Recovers the previous backup if a backup run was aborted

### After the move
- Assistant: activation, PC name, drivers, programs of the old hardware, leftover devices, disk space, sign-in
- Driver export of the target PC before the restore; missing drivers via Windows Update and the driver folder
