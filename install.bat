@echo off
REM Double-click to set up Nim BindWeb WASM IDE on Windows.
setlocal
set "SCRIPT_DIR=%~dp0"
powershell -NoProfile -ExecutionPolicy Bypass -File "%SCRIPT_DIR%install.ps1" %*
echo.
pause
