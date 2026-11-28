@echo off
rem System monitor launcher. Double-click it. Asks for admin (for the CPU sensors); click No to run without them.
rem Uses PowerShell 7 if installed, else the Windows PowerShell every Windows 10/11 has.
rem Options go after the file name, for example:  "Start System Monitor.bat" -Highlight Cyberpunk2077
set "PS=powershell.exe"
where pwsh.exe >nul 2>&1 && set "PS=pwsh.exe"
if exist "%ProgramFiles%\PowerShell\7\pwsh.exe" set "PS=%ProgramFiles%\PowerShell\7\pwsh.exe"
"%PS%" -NoProfile -ExecutionPolicy Bypass -File "%~dp0sysmon.ps1" -Elevate %*
if errorlevel 1 pause
