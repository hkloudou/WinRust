# Dot-sourced by the build scripts: turns -Arch into what cargo and the copy steps need.
#   . "$PSScriptRoot\arch.ps1"; $a = Get-Arch $Arch
#   $a.Cargo    extra cargo arguments (none for x64: the host build, as before)
#   $a.Out      cargo's output folder under a project's target\
#   $a.Payload  the payload folder under the repository root that build.rs reads for this architecture
# x64 is the host build in target\release. x86 is i686-pc-windows-msvc (32-bit Windows 10) and needs
#   rustup target add i686-pc-windows-msvc
function Get-Arch([string]$Arch) {
    switch ($Arch) {
        'x64' { @{ Cargo = @(); Out = 'release'; Payload = 'payload' } }
        'x86' {
            if (-not ((rustup target list --installed) -contains 'i686-pc-windows-msvc')) { throw 'the 32-bit target is not installed: rustup target add i686-pc-windows-msvc' }
            @{ Cargo = @('--target', 'i686-pc-windows-msvc'); Out = 'i686-pc-windows-msvc\release'; Payload = 'payload\x86' }
        }
        default { throw "unknown -Arch $Arch (x64 or x86)" }
    }
}
