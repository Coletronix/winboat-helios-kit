@echo off
rem WinBoat Helios kit: Windows side. Double-click (or Win+R) to run.
net session >nul 2>&1
if errorlevel 1 (
  rem Path via the environment, not inline: a quote in the path would break the command.
  set "HELIOS_SELF=%~f0"
  powershell -NoProfile -Command "Start-Process -Verb RunAs -FilePath $env:HELIOS_SELF"
  exit /b
)
title WinBoat Helios setup
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0Setup.ps1"
if errorlevel 1 echo. & echo Setup hit an error. Logs: C:\ProgramData\WinBoatHelios\setup.log and build.log
echo.
pause
