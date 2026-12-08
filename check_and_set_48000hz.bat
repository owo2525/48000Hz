@echo off
setlocal
chcp 65001 >nul
title Yamaha AG03MK2 48000Hz Check ^& Test

powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0check_and_set_48000hz.ps1" %*
set "EXIT_CODE=%ERRORLEVEL%"

echo.
echo(%*| findstr /i /r "no-pause nopause" >nul
if errorlevel 1 (
    pause
)
exit /b %EXIT_CODE%
