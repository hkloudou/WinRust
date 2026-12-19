# Builds every plugin and copies the exes listed in payload.txt into payload\. No admin needed.
#   powershell -ExecutionPolicy Bypass -File scripts\build-plugins.ps1
#   powershell -ExecutionPolicy Bypass -File scripts\build-plugins.ps1 -Arch x86    the 32-bit build, into payload\x86
# cargo only rebuilds what changed, so this is also the fast path after editing one plugin.
param([ValidateSet('x64', 'x86')][string]$Arch = 'x64')
$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot
. "$PSScriptRoot\arch.ps1"
$a = Get-Arch $Arch
function Build([string]$dir, [string[]]$more) {
    Push-Location $dir
    try { cargo build --release @($a.Cargo) @more; if ($LASTEXITCODE) { throw "cargo build failed in $dir" } } finally { Pop-Location }
}
Build $root '--workspace', '--exclude', 'plugin-launcher' # the launcher embeds payload\, so it is built after the copy
Build "$root\plugins\rust-search" @()                     # outside the workspace (needs panic = unwind, see Cargo.toml)
$payload = Join-Path $root $a.Payload
New-Item -ItemType Directory -Force $payload | Out-Null
foreach ($l in Get-Content "$root\payload.txt") {
    if ($l -match '^\s*(#|$)') { continue }
    $name, $src = $l -split '=', 2
    # payload.txt names the x64 output folder; another architecture has its own under target\
    $src = $src.Trim() -replace 'target/release/', "target/$($a.Out)/"
    Copy-Item (Join-Path $root $src) (Join-Path $payload $name.Trim()) -Force
}
Write-Host "$($a.Payload)\ refreshed"
