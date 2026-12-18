# Publishes a GitHub release with a fresh WinRust.exe (x64) and WinRust-x86.exe (32-bit Windows 10).
#   release.ps1 v0.2.0 [-Notes "text"]
# Rebuilds everything for both architectures (build-all.ps1), pushes pending changes, tags, uploads the exes.
# For the auto-updater (src/update) it also uploads a manifest per architecture (manifest.txt and manifest-x86.txt, each
# with its .sig), signed with the private key in %USERPROFILE%\.winrust\update-signing.key (tools/winrust-sign).
# Without that key the release stops. The 32-bit build needs: rustup target add i686-pc-windows-msvc
param([Parameter(Mandatory)][string]$Version, [string]$Notes)
$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot
Set-Location $root
if ($Version -notmatch '^v\d+\.\d+\.\d+$') { throw 'version must look like v0.2.0' }
# the installer shows its own version (CARGO_PKG_VERSION) and compares it with the latest release
$toml = Get-Content "$root\Cargo.toml" -Raw
$toml = [regex]::Replace($toml, '(?m)^version = "[^"]*"', "version = `"$($Version.TrimStart('v'))`"", 1)
[IO.File]::WriteAllText("$root\Cargo.toml", $toml)
. "$PSScriptRoot\arch.ps1"
Get-Arch x86 | Out-Null # a missing 32-bit target stops here, not after the x64 build
foreach ($arch in 'x64', 'x86') { & "$PSScriptRoot\build-all.ps1" -Arch $arch }
cargo build --release -p winrust-sign; if ($LASTEXITCODE) { throw 'winrust-sign build failed' } # a tool of this machine: the host build
# signed before anything is pushed or tagged: a missing key must not leave a half-made release
$dir = Join-Path $env:TEMP "winrust-release-$Version"
if (Test-Path $dir) { Remove-Item $dir -Recurse -Force }
New-Item -ItemType Directory $dir | Out-Null
$sha = { param($p) (Get-FileHash $p -Algorithm SHA256).Hash.ToLower() }
# x64 keeps the plain names (installed copies of older releases ask for them); the 32-bit files carry -x86 (src/update/manifest.rs)
foreach ($arch in 'x64', 'x86') {
    $suffix = if ($arch -eq 'x86') { '-x86' } else { '' }
    $exe = Join-Path $dir "WinRust$suffix.exe"
    Copy-Item "$root\target\$((Get-Arch $arch).Out)\plugin-launcher.exe" $exe -Force
    # manifest names are the payload.txt names, the same for both architectures: the updater adds the suffix to find the asset
    # (which also gets dots for spaces: GitHub would rename it that way anyway)
    $lines = @('winrust-manifest 1', "version $Version", "$(& $sha $exe) WinRust.exe")
    # only the installer is attached (the plugins ride inside it); the manifest lists it alone, which the auto-updater accepts
    $manifest = Join-Path $dir "manifest$suffix.txt"
    [IO.File]::WriteAllText($manifest, ($lines -join "`n") + "`n", (New-Object Text.UTF8Encoding $false))
    & "$root\target\release\winrust-sign.exe" sign $manifest (Join-Path $dir "manifest$suffix.sig")
    if ($LASTEXITCODE) { throw 'signing failed: is the key in %USERPROFILE%\.winrust\update-signing.key?' }
}
$assets = @(Get-ChildItem $dir | ForEach-Object FullName)
& "$PSScriptRoot\publish.ps1" -Message "Release $Version"
# publish.ps1 fails without stopping this script (main moved while we built): never tag a commit main does not have
$remote = "$(git ls-remote origin refs/heads/main)".Split("`t")[0]
if ($remote -ne (git rev-parse HEAD)) { throw "main on GitHub is not this commit: merge origin/main and run the release again" }
git tag $Version
git push origin $Version
if ($Notes) {
    # through a file: Windows PowerShell mangles double quotes inside a multi-line argument to a native exe
    $nf = Join-Path $env:TEMP "winrust-notes-$Version.md"
    [IO.File]::WriteAllText($nf, $Notes, (New-Object Text.UTF8Encoding $false))
    gh release create $Version @assets --repo Lemxy/WinRust --title "WinRust $Version" --notes-file $nf
    Remove-Item $nf
}
else { gh release create $Version @assets --repo Lemxy/WinRust --title "WinRust $Version" --generate-notes }
if ($LASTEXITCODE) { throw "gh release create failed (the tag $Version is already pushed: rerun only this step)" }
