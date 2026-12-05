@echo off
setlocal EnableExtensions
title Laptop Check
net session >nul 2>&1
if %errorlevel%==0 goto run

echo.
echo Laptop Check needs administrator rights to read the SSD health data.
echo Windows will ask for permission now - press Yes.
echo.
powershell -NoProfile -ExecutionPolicy Bypass -Command "try { Start-Process -FilePath '%~f0' -Verb RunAs -ErrorAction Stop } catch { Write-Host ''; Write-Host 'Permission was not given.' -ForegroundColor Yellow; Write-Host 'Right-click run-check.bat and choose Run as administrator.' -ForegroundColor Yellow; Start-Sleep -Seconds 10 }"
exit /b

:run
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0laptop-check.ps1"
echo.
pause
