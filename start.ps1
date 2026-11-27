<#
.SYNOPSIS
  Easy 1-command launcher for Nim BindWeb WASM IDE on Windows.

.EXAMPLES
  .\start.ps1
  .\start.ps1 -Dir C:\Users\You\my-nim-app
  .\start.ps1 -Static
  .\start.ps1 -BuildServer
  .\start.ps1 -Port 8471 -Token
#>
param(
  [string]$HostAddr = "127.0.0.1",
  [int]$Port = 8471,
  [string[]]$Dir = @(),
  [switch]$Static,
  [switch]$Token,
  [switch]$NoOpen,
  [switch]$BuildServer
)

$ErrorActionPreference = "Stop"
$Root = Split-Path -Parent $MyInvocation.MyCommand.Path
$Dist = Join-Path $Root "dist"
$BinExe = Join-Path $Root "bin\ideserve.exe"
$PyServer = Join-Path $Root "server\ide_local_server.py"

if (-not (Test-Path (Join-Path $Dist "index.html"))) {
  Write-Host "ERROR: dist\index.html not found in $Root" -ForegroundColor Red
  exit 1
}

function Find-Python {
  foreach ($cmd in @("py", "python", "python3")) {
    $found = Get-Command $cmd -ErrorAction SilentlyContinue
    if ($found) {
      try {
        if ($cmd -eq "py") {
          $v = & py -3 --version 2>&1
          if ($LASTEXITCODE -eq 0) { return @("py", "-3") }
        } else {
          $v = & $cmd --version 2>&1
          if ($LASTEXITCODE -eq 0 -and ($v -match "Python 3")) { return @($cmd) }
        }
      } catch {}
    }
  }
  return $null
}

if ($BuildServer) {
  if (-not (Get-Command "nim" -ErrorAction SilentlyContinue)) {
    Write-Host "ERROR: -BuildServer requires Nim (https://nim-lang.org/install_windows.html)" -ForegroundColor Red
    exit 1
  }
  New-Item -ItemType Directory -Force -Path (Join-Path $Root "bin") | Out-Null
  Write-Host "[ide] Compiling native Windows server -> bin\ideserve.exe ..." -ForegroundColor Cyan
  & nim c -d:release -o:$BinExe (Join-Path $Root "server\ideserve.nim")
  if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
}

$Url = "http://${HostAddr}:${Port}/"

if (-not $NoOpen) {
  Start-Job -ScriptBlock { param($u) Start-Sleep -Seconds 1; Start-Process $u } -ArgumentList $Url | Out-Null
}

if ($Static) {
  Write-Host "[ide] Starting Option A (Browser-Only Static Mode) at $Url" -ForegroundColor Green
  $py = Find-Python
  if ($py) {
    if ($py.Length -eq 2) {
      & $py[0] $py[1] -m http.server $Port --bind $HostAddr -d $Dist
    } else {
      & $py[0] -m http.server $Port --bind $HostAddr -d $Dist
    }
    exit $LASTEXITCODE
  }
  Write-Host "ERROR: Python 3 not found. Install Python 3 from https://www.python.org/downloads/ (check 'Add Python to PATH') or run .\install.ps1" -ForegroundColor Red
  exit 1
}

# Option B: Local Folder Mode
if ($Dir.Count -eq 0 -and -not (Test-Path (Join-Path $Root "workspaces.conf"))) {
  $Dir = @((Get-Location).Path)
}

$UseLocalOpen = (-not $Token) -and ($HostAddr -in @("127.0.0.1", "localhost", "::1"))

Write-Host "=========================================================" -ForegroundColor Cyan
Write-Host "  Nim BindWeb WASM IDE (Option B: Local Folder Mode)" -ForegroundColor Cyan
Write-Host "  URL: $Url" -ForegroundColor Green
Write-Host "  Press Ctrl+C to stop." -ForegroundColor Gray
Write-Host "=========================================================" -ForegroundColor Cyan

$CommonArgs = @("--host", $HostAddr, "--port", "$Port", "--web", $Dist)
if ($UseLocalOpen) { $CommonArgs += "--local-open" }
foreach ($d in $Dir) { $CommonArgs += @("--dir", $d) }

if (Test-Path $BinExe) {
  & $BinExe @CommonArgs
  exit $LASTEXITCODE
}

$py = Find-Python
if ($py) {
  if ($py.Length -eq 2) {
    & $py[0] $py[1] $PyServer @CommonArgs
  } else {
    & $py[0] $PyServer @CommonArgs
  }
  exit $LASTEXITCODE
}

if (Get-Command "nim" -ErrorAction SilentlyContinue) {
  New-Item -ItemType Directory -Force -Path (Join-Path $Root "bin") | Out-Null
  Write-Host "[ide] Building native bin\ideserve.exe (first run only)..." -ForegroundColor Cyan
  & nim c -d:release -o:$BinExe (Join-Path $Root "server\ideserve.nim")
  if ($LASTEXITCODE -eq 0) {
    & $BinExe @CommonArgs
    exit $LASTEXITCODE
  }
}

Write-Host "" 
Write-Host "ERROR: Neither Python 3 nor Nim was found on this PC." -ForegroundColor Red
Write-Host "Easiest fix: run install.bat (or install Python 3 from https://www.python.org/downloads/)." -ForegroundColor Yellow
exit 1
