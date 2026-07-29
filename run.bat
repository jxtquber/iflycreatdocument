@echo off
title iFlyNoteSync

where powershell >nul 2>&1
if errorlevel 1 (
    echo [ERROR] PowerShell not found. Please enable Windows PowerShell.
    pause
    exit /b 1
)

powershell -STA -ExecutionPolicy Bypass -File "%~dp0iFlyNoteSync.ps1"

if errorlevel 1 (
    echo.
    echo [ERROR] Program exited with code %errorlevel%
    pause
)
