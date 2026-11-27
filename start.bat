@echo off
REM Double-click or run from CMD to start Nim BindWeb WASM IDE on Windows.
REM Examples:
REM   start.bat
REM   start.bat -Dir "C:\Users\You\my-project"
REM   start.bat -Static
setlocal
set "SCRIPT_DIR=%~dp0"
powershell -NoProfile -ExecutionPolicy Bypass -File "%SCRIPT_DIR%start.ps1" %*
if errorlevel 1 (
  echo.
  pause
)
