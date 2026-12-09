@echo off
setlocal EnableExtensions

rem Single parenthesized block keeps cmd.exe safe even if update.bat itself is replaced during self-update.
(
    if not exist "%~dp0update.ps1" (
        echo [ERROR] installer\update.ps1 not found.
        pause
        exit /b 1
    )

    if "%~1"=="" (
        powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0update.ps1"
    ) else (
        powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0update.ps1" -Archive "%~1"
    )

    if errorlevel 1 (
        echo.
        pause
        exit /b 1
    ) else (
        echo.
        pause
        exit /b 0
    )
)
