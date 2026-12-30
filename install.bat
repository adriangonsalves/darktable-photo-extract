@echo off
setlocal
rem sets up photo extract for darktable. double-click it, or give another darktable settings folder
rem started from PowerShell 7, its module folders would confuse the built-in PowerShell
set "PSModulePath="
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0install.ps1" %*
set RESULT=%ERRORLEVEL%
if "%~1"=="" pause
exit /b %RESULT%
