<#
.SYNOPSIS
    One-click Vivic Dive launcher for Windows 10 / Windows 11.
.DESCRIPTION
    Bootstraps a local Python virtual environment (.venv), starts the Vivic Dive
    orchestrator brain on ws://127.0.0.1:8765/v1/session, and launches the native
    Win32 click-through Screen-Edge Glow + Live Task Queue + File Staging Hub client.
.EXAMPLE
    $env:VIVIC_VOICE_KEY = "your-vivic-key"
    $env:OPENROUTER_API_KEY = "your-planner-key"
    .\scripts\run_windows.ps1
#>
param(
    [string]$BrainHost = "127.0.0.1",
    [int]$Port = 8765,
    [string]$Mode = "dry-run",
    [switch]$DriveConsent,
    [string]$LiveProvider = "vivic:duplex-live-1",
    [string]$Aura = "standard",
    [switch]$NoLive
)

$ErrorActionPreference = "Stop"
$Root = Split-Path -Parent $PSScriptRoot
Set-Location $Root

$Py = Join-Path $Root ".venv\Scripts\python.exe"
if (-not (Test-Path $Py)) {
    Write-Host "==> Bootstrapping Python virtual environment (.venv)..." -ForegroundColor Cyan
    if (Get-Command uv -ErrorAction SilentlyContinue) {
        uv venv .venv --python ">=3.11"
        uv pip install --python $Py -e ".[voice]"
    } else {
        python -m venv .venv
        & $Py -m pip install --upgrade pip
        & $Py -m pip install -e ".[voice]"
    }
}

Write-Host "==> Starting Vivic Dive Brain on ws://${BrainHost}:${Port}/v1/session ..." -ForegroundColor Cyan
$BrainProc = Start-Process -FilePath $Py `
    -ArgumentList @("-m", "freefall.cli", "serve", "--host", $BrainHost, "--port", "$Port") `
    -PassThru -NoNewWindow

try {
    Start-Sleep -Seconds 2
    $ClientArgs = @(
        "-m", "freefall.cli", "win-client",
        "--brain", "ws://${BrainHost}:${Port}/v1/session",
        "--mode", $Mode,
        "--live-provider", $LiveProvider,
        "--aura", $Aura
    )
    if ($DriveConsent) { $ClientArgs += "--drive-consent" }
    if ($NoLive) { $ClientArgs += "--no-live" }

    Write-Host "==> Launching Vivic Dive Windows Desktop Client (Glow + Queue + File Hub)..." -ForegroundColor Green
    & $Py @ClientArgs
} finally {
    if ($BrainProc -and -not $BrainProc.HasExited) {
        Write-Host "==> Stopping Vivic Dive Brain..." -ForegroundColor Yellow
        Stop-Process -Id $BrainProc.Id -Force -ErrorAction SilentlyContinue
    }
}
