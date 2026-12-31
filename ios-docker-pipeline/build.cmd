@echo off
rem Checks and builds the iOS app. Every option of build.ps1 passes straight through:
rem   build.cmd
rem   build.cmd -VerifyOnly -Yes
rem See README.md.
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0build.ps1" %*
exit /b %ERRORLEVEL%
