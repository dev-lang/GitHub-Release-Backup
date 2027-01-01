@echo off
rem Prueba completa con un doble clic. Deja el resultado en RESULTADO.txt.
title Prueba de GitHub Release Backup
if not exist "%~dp0tests\Probar-Todo.ps1" (
  echo Primero extrae el zip completo en una carpeta y abri PROBAR.cmd desde ahi.
  pause
  exit /b 1
)
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0tests\Probar-Todo.ps1" %*
set RESULTADO=%ERRORLEVEL%
echo.
pause
exit /b %RESULTADO%
