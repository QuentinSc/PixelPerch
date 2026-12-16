<#
.SYNOPSIS
    Syncs the local fork (feat/pulse-panel) with upstream Rover1218/PixelPerch,
    runs tests, rebuilds release and reinstalls app\pixelperch.exe.
#>
param(
    [switch]$Push
)

$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot -Parent
$env:TEMP = Join-Path $root '.tmp'
$env:TMP = $env:TEMP
New-Item -ItemType Directory -Force $env:TEMP | Out-Null
if (Test-Path 'E:\Rust\cargo\bin') {
    $env:RUSTUP_HOME = 'E:\Rust\rustup'
    $env:CARGO_HOME = 'E:\Rust\cargo'
    $env:Path = "E:\Rust\cargo\bin;$env:Path"
}

Push-Location $root
try {
    $status = git status --porcelain
    if ($status) {
        throw "Working tree has uncommitted changes. Commit or stash first."
    }

    Write-Host "Fetching upstream (Rover1218/PixelPerch)..."
    git fetch upstream
    if ($LASTEXITCODE -ne 0) { throw "git fetch upstream failed" }

    Write-Host "Rebasing onto upstream/main..."
    git rebase upstream/main
    if ($LASTEXITCODE -ne 0) {
        git rebase --abort | Out-Null
        throw "Rebase conflict detected; aborted cleanly. Resolve manually."
    }

    Write-Host "Running cargo test --quiet..."
    cargo test --quiet
    if ($LASTEXITCODE -ne 0) { throw "cargo test failed" }

    Write-Host "Stopping running pixelperch.exe..."
    Get-Process -Name pixelperch -ErrorAction SilentlyContinue | Stop-Process -Force

    Write-Host "Building & installing release..."
    & (Join-Path $PSScriptRoot 'install.ps1')

    if ($Push) {
        Write-Host "Pushing rebased branch to origin..."
        git push --force-with-lease origin HEAD
        if ($LASTEXITCODE -ne 0) { throw "git push failed" }
    }

    if (-not (Get-Process -Name pixelperch -ErrorAction SilentlyContinue)) {
        Start-Process (Join-Path $root 'app\pixelperch.exe')
    }
    Start-ScheduledTask -TaskName "PixelPerch-PulseCollector" -ErrorAction SilentlyContinue
    Write-Host "Done: fork synced, tested, rebuilt and restarted."
} finally {
    Pop-Location
}
