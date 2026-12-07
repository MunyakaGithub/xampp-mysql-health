@echo off
rem Wrapper for mysql-health.ps1
rem   double-click  -> check only
rem   mysql-health.bat -Fix -StartServer -Dump   -> repair, start, dump
setlocal
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0mysql-health.ps1" %* -Wait
set RC=%ERRORLEVEL%
endlocal & exit /b %RC%
