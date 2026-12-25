@echo off
setlocal
powershell.exe -NoLogo -NoProfile -STA -ExecutionPolicy Bypass -File "%~dp0doubao-ask.ps1" %*
exit /b %ERRORLEVEL%
