$ErrorActionPreference = "Stop"

$RootDir = Split-Path -Parent (Split-Path -Parent $MyInvocation.MyCommand.Path)
Push-Location $RootDir

try {
    Write-Host "==> Syncing SkyHarness Windows dependencies via uv..."
    uv sync --extra desktop --extra windows --extra dev

    Write-Host "==> Running pytest suite..."
    uv run pytest

    Write-Host "==> Packaging SkyHarnessWin.exe with PyInstaller..."
    uv run pyinstaller `
        --noconfirm `
        --clean `
        --windowed `
        --name SkyHarnessWin `
        --paths src `
        --collect-submodules skyharness_win `
        src/skyharness_win/app/main.py

    Write-Host "==> Done! Output located in: $RootDir\dist\SkyHarnessWin\SkyHarnessWin.exe"
}
finally {
    Pop-Location
}
