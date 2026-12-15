@echo off
rem Starts the backup menu (asks for administrator rights automatically)
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0SystemBackup.ps1"
