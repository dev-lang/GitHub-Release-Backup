@echo off
rem Abre la interfaz grafica de GitHub Release Backup.
start "" powershell.exe -NoProfile -ExecutionPolicy Bypass -STA -WindowStyle Hidden -File "%~dp0Backup-GitHub-GUI.ps1"
