@echo off
rem Ejecuta Backup-GitHub.ps1 con los parametros indicados.
if "%~1"=="" (
  echo Uso: Backup-GitHub.cmd -Repository "https://github.com/dueno/repo" [-Destination "D:\GitHub-Backups"] [-Snapshot]
  echo      Backup-GitHub.cmd -RepositoryList "D:\listas\repos.txt" [-Snapshot] [-VerifyOnly]
  echo Para la interfaz grafica, abri Backup-GitHub-GUI.cmd.
  pause
  exit /b 1
)
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0Backup-GitHub.ps1" %*
exit /b %ERRORLEVEL%
