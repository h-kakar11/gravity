@echo off
rem One-click launcher: builds Gravity only when needed, then opens it. See scripts\launch.ps1.
cd /d "%~dp0"
powershell -NoProfile -ExecutionPolicy Bypass -File "scripts\launch.ps1" %*
