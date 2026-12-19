@echo off
rem Moves this Windows session back to the console so Looking Glass shows it again
rem (WinBoat apps and the WinBoat desktop use RDP, which takes the session over).
net session >nul 2>&1
if errorlevel 1 (
  rem Path via the environment, not inline: a quote in the path would break the command.
  set "HELIOS_SELF=%~f0"
  powershell -NoProfile -Command "Start-Process -Verb RunAs -FilePath $env:HELIOS_SELF"
  exit /b
)
powershell -NoProfile -Command "& $env:windir\System32\tscon.exe ((Get-Process -Id $PID).SessionId) /dest:console"
