@echo off
rem Double-click this file to set up VODKA and create the Desktop icon. It runs Setup-Vodka.ps1 beside it.
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0Setup-Vodka.ps1" %*
echo.
pause
