@echo off
rem Compara dos carpetas por contenido (SHA256) con Compare-Folders.ps1.
rem El "\." final evita que una barra antes de la comilla rompa el argumento.
if "%~2"=="" (
  echo Uso: Compare-Folders.cmd "D:\carpeta-A" "E:\carpeta-B"
  echo Solo lee: no cambia nada en ninguna de las dos.
  echo Para la interfaz grafica, abri Backup-GitHub-GUI.cmd y toca "Comparar carpetas...".
  pause
  exit /b 1
)
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0Compare-Folders.ps1" -FolderA "%~f1\." -FolderB "%~f2\."
exit /b %ERRORLEVEL%
