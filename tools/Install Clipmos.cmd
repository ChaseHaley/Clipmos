@echo off
rem Double-click to install or update Clipmos from this extracted release folder.
rem Runs install.ps1 beside this file without changing the system's PowerShell execution policy.
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0install.ps1"
rem A missing script exits with a negative code, which "if errorlevel 1" would miss.
if %errorlevel% neq 0 (
    echo.
    echo Clipmos was not installed. See the error above.
) else (
    echo.
    echo Clipmos is installed. Open it from the Start menu.
)
pause
