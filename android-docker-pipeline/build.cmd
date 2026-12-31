@echo off
rem Builds the Android app in a Linux container. Every option of build.ps1 passes straight through:
rem   build.cmd
rem   build.cmd -Install -Yes
rem See README.md.
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0build.ps1" %*
exit /b %ERRORLEVEL%
