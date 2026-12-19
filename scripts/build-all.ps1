# Full build: every plugin into payload\, then the launcher with all of them embedded (one self-contained exe).
#   powershell -ExecutionPolicy Bypass -File scripts\build-all.ps1
#   powershell -ExecutionPolicy Bypass -File scripts\build-all.ps1 -Arch x86    the 32-bit installer (for 32-bit Windows 10 only)
#   powershell -ExecutionPolicy Bypass -File scripts\build-all.ps1 -NoUpdate    an installer without automatic updates
# Close a running plugin-launcher.exe first.
param([ValidateSet('x64', 'x86')][string]$Arch = 'x64', [switch]$NoUpdate)
$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot
. "$PSScriptRoot\arch.ps1"
$a = Get-Arch $Arch
& "$PSScriptRoot\build-plugins.ps1" -Arch $Arch
Push-Location $root
# -NoUpdate: without the self-update feature (Cargo.toml) the installer registers no update task and never goes online
$features = if ($NoUpdate) { @('--no-default-features') } else { @() }
try { cargo build --release @($a.Cargo) -p plugin-launcher @features; if ($LASTEXITCODE) { throw 'launcher build failed' } } finally { Pop-Location }
Write-Host "done: $root\target\$($a.Out)\plugin-launcher.exe"
