@echo off
rem Startet das Backup-Menue (fragt automatisch nach Admin-Rechten)
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0SystemBackup.ps1"
