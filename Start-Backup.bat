@echo off
rem Starts Winzilla Backup (asks for administrator rights automatically)
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0SystemBackup.ps1"
