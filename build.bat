@echo off
setlocal
cd /d "%~dp0"
set "ODIN=%~dp0..\odin\dist\odin.exe"
if not exist "%ODIN%" set "ODIN=odin"
"%ODIN%" build ui -out:ui.exe
if errorlevel 1 goto failed
"%ODIN%" build cmd -out:yggdrasil.exe
if errorlevel 1 goto failed
echo Built ui.exe and yggdrasil.exe
pause
exit /b 0
:failed
echo Build failed. See the messages above.
pause
exit /b 1
