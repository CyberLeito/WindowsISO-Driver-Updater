@echo off
setlocal
set "PSModulePath=%SystemRoot%\System32\WindowsPowerShell\v1.0\Modules"
set "engine=%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe"
if /i "%~1"=="-Console" goto console
start "" "%engine%" -NoProfile -STA -WindowStyle Hidden -File "%~dp0WindowsISOupdater\tools\Update-ISO.ps1" %*
exit /b %errorlevel%
:console
"%engine%" -NoProfile -STA -File "%~dp0WindowsISOupdater\tools\Update-ISO.ps1" %*
set "result=%errorlevel%"
if not "%result%"=="0" echo Check the error above and the latest run in "%~dp0WindowsISOupdater\logs".
exit /b %result%
