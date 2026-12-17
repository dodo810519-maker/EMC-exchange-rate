@echo off
cd /d "%~dp0"
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0\server.ps1"
echo.
echo 伺服器已停止。
pause
