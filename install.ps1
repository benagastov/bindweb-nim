<#
.SYNOPSIS
  Beginner-friendly installer for Nim BindWeb WASM IDE on Windows.
  No administrator rights required.
#>
$ErrorActionPreference = "Stop"
$Root = Split-Path -Parent $MyInvocation.MyCommand.Path

Write-Host "=========================================================" -ForegroundColor Cyan
Write-Host "  Nim BindWeb WASM IDE — Windows Setup" -ForegroundColor Cyan
Write-Host "=========================================================" -ForegroundColor Cyan
Write-Host "Folder: $Root"
Write-Host ""

$HasPy = $false
foreach ($cmd in @("py", "python", "python3")) {
  if (Get-Command $cmd -ErrorAction SilentlyContinue) {
    try {
      $v = if ($cmd -eq "py") { & py -3 --version 2>&1 } else { & $cmd --version 2>&1 }
      if ($LASTEXITCODE -eq 0 -and ($v -match "Python 3")) {
        Write-Host "[OK] Python 3 found: $v" -ForegroundColor Green
        $HasPy = $true
        break
      }
    } catch {}
  }
}
if (-not $HasPy) {
  Write-Host "[!!] Python 3 not found." -ForegroundColor Yellow
}

$HasNim = $null -ne (Get-Command "nim" -ErrorAction SilentlyContinue)
if ($HasNim) {
  $nv = (& nim --version | Select-Object -First 1)
  Write-Host "[OK] Nim found: $nv" -ForegroundColor Green
  New-Item -ItemType Directory -Force -Path (Join-Path $Root "bin") | Out-Null
  $BinExe = Join-Path $Root "bin\ideserve.exe"
  Write-Host "[..] Compiling native Windows Option B server -> bin\ideserve.exe ..." -ForegroundColor Cyan
  & nim c -d:release -o:$BinExe (Join-Path $Root "server\ideserve.nim")
  if ($LASTEXITCODE -eq 0) {
    Write-Host "[OK] Built native server: $BinExe" -ForegroundColor Green
  } else {
    Write-Host "[WARN] Native Nim build failed; start.bat will use Python 3 server instead." -ForegroundColor Yellow
  }
} else {
  Write-Host "[--] Native Nim not installed (optional: the IDE compiles Nim -> WASM inside your browser!)." -ForegroundColor Gray
}

if (-not $HasPy -and -not $HasNim) {
  Write-Host ""
  Write-Host "Installing Python 3 is the fastest way to run the local IDE server." -ForegroundColor Yellow
  if (Get-Command "winget" -ErrorAction SilentlyContinue) {
    Write-Host "Run this command in PowerShell to install Python 3 automatically:" -ForegroundColor Cyan
    Write-Host "  winget install -e --id Python.Python.3.12" -ForegroundColor White
  } else {
    Write-Host "Download Python 3 from https://www.python.org/downloads/ (check 'Add Python to PATH')." -ForegroundColor White
  }
  exit 1
}

$WsConf = Join-Path $Root "workspaces.conf"
if (-not (Test-Path $WsConf)) {
  Copy-Item (Join-Path $Root "deploy\workspaces.conf") $WsConf
  Write-Host "[OK] Created $WsConf" -ForegroundColor Green
}

# Create a convenient Desktop shortcut
try {
  $Desktop = [Environment]::GetFolderPath("Desktop")
  if ($Desktop -and (Test-Path $Desktop)) {
    $Shell = New-Object -ComObject WScript.Shell
    $Lnk = $Shell.CreateShortcut((Join-Path $Desktop "Nim BindWeb WASM IDE.lnk"))
    $Lnk.TargetPath = Join-Path $Root "start.bat"
    $Lnk.WorkingDirectory = $Root
    $Lnk.Description = "Launch Nim BindWeb WASM IDE locally"
    $Lnk.Save()
    Write-Host "[OK] Created Desktop shortcut: Nim BindWeb WASM IDE" -ForegroundColor Green
  }
} catch {
  Write-Host "[--] Skipped Desktop shortcut." -ForegroundColor Gray
}

Write-Host ""
Write-Host "Setup complete!" -ForegroundColor Green
Write-Host "  Double-click start.bat (or the Desktop shortcut), OR run:"
Write-Host "    .\start.ps1 -Dir C:\path\to\your\project   (Option B: edit local folders)"
Write-Host "    .\start.ps1 -Static                        (Option A: browser-only mode)"
Write-Host "  Read TUTORIAL.md for the full step-by-step guide."
