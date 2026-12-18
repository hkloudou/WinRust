# The one command that says whether a change is good: clippy (warnings are errors) and tests of all three Cargo projects.
#   check.ps1              everything
#   check.ps1 -p topbar    only one workspace package
#   check.ps1 -Arch x86    the same for the 32-bit build (its tests run on 64-bit Windows too)
param([Alias('p')][string]$Package, [ValidateSet('x64', 'x86')][string]$Arch = 'x64')
$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot
. "$PSScriptRoot\arch.ps1"
$a = Get-Arch $Arch
$target = $a.Cargo
# the installer embeds the plugin exes (build.rs), so it cannot compile with an empty payload\
if (-not $Package -and -not (Test-Path "$root\$($a.Payload)\*.exe")) { & "$PSScriptRoot\build-plugins.ps1" -Arch $Arch; if ($LASTEXITCODE) { exit 1 } }

$runs = if ($Package) { , @($root, @('-p', $Package)) } elseif ($Arch -eq 'x86') {
    # chrome-rs is not in the installer, and its JavaScript engine (rquickjs) ships no bindings for i686-pc-windows-msvc
    @($root, @('--workspace')), @("$root\plugins\rust-search", @())
} else {
    @($root, @('--workspace')), @("$root\plugins\rust-search", @()), @("$root\plugins\chrome-rs", @())
}
foreach ($r in $runs) {
    Push-Location $r[0]
    $sel = $r[1]
    cargo clippy @target @sel --all-targets -- -D warnings; $c = $LASTEXITCODE
    if (-not $c) { cargo test @target @sel; $c = $LASTEXITCODE }
    Pop-Location
    if ($c) { Write-Host "check: FAILED in $($r[0])" -ForegroundColor Red; exit 1 }
}
Write-Host 'check: OK' -ForegroundColor Green
