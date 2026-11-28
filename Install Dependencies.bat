@echo off
rem Installs what the CPU sensors need: PowerShell 7.4+, the PawnIO driver and the sensor libraries in .\lib.
rem Asks for admin. Add -CheckOnly to only see what is installed.
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0install-deps.ps1" %*
if errorlevel 1 pause
