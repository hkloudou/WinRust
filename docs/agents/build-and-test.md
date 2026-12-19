# Build and test

## The check that decides if a change is good

```powershell
powershell -ExecutionPolicy Bypass -File scripts\check.ps1            # clippy (warnings are errors) + tests, all three Cargo projects
powershell -ExecutionPolicy Bypass -File scripts\check.ps1 -p topbar  # one workspace package
```

It covers the workspace, `plugins/rust-search` and `plugins/chrome-rs`. If `payload\` has no exes it builds the plugins first, because
the installer embeds them (`build.rs`) and does not compile with an empty payload.

`vendor/rust-glass` is a separate project: run `cargo test` inside it if you change it.

## Build

| Goal | Command |
|---|---|
| Everything (plugins, then `payload\`, then the installer) | `powershell -ExecutionPolicy Bypass -File scripts\build-all.ps1` |
| Only the plugins | `scripts\build-plugins.ps1` |
| Only the installer (needs a filled `payload\`) | `cargo build --release -p plugin-launcher` |

Every workspace exe lands in `target\release`. Close a running `plugin-launcher.exe` before rebuilding. The embedded exe list is
`payload.txt`.

### Without automatic updates

`scripts\build-all.ps1 -NoUpdate` (`cargo build --release -p plugin-launcher --no-default-features`) builds the installer
without the `self-update` feature: no `WinRust-update` task, no look for a newer release when the window opens, and
`autoupdate` only says so. `check.ps1` covers the default build; the switch is one constant (`ENABLED` in `src/update/mod.rs`),
so both builds compile the same code.

### The 32-bit build

`build-all.ps1`, `build-plugins.ps1` and `check.ps1` take `-Arch x86` (default `x64`, the host build as before). It needs
`rustup target add i686-pc-windows-msvc` once.

| | x64 | `-Arch x86` |
|---|---|---|
| cargo | no `--target` | `--target i686-pc-windows-msvc` |
| exes | `target\release` | `target\i686-pc-windows-msvc\release` |
| what the installer embeds | `payload\` | `payload\x86\` |
| release files | `WinRust.exe`, `manifest.txt`, `manifest.sig` | `WinRust-x86.exe`, `manifest-x86.txt`, `manifest-x86.sig` |

`build.rs` refuses a payload exe of the wrong architecture. The 32-bit build is for 32-bit Windows 10 only (see
`docs/agents/gotchas.md`); its tests still run on 64-bit Windows. `dev-update.ps1`, `update-plugin.ps1` and `user-mode.ps1`
work on the x64 build only. Code that depends on the pointer size (an OS struct read by offset, `std::arch`) must cover
both: CI builds and tests both architectures.
`check.ps1 -Arch x86` leaves out `plugins/chrome-rs`: it is not in the installer, and `rquickjs` ships no bindings for
`i686-pc-windows-msvc`.

### Install test on a throwaway Windows

`install`, `uninstall` and `rollback` change the system, so they are tested on machines that are thrown away. Both tests run
`scripts/vm/guest.ps1` (it refuses to start anywhere else): install every plugin but `debloat` and `purge`, uninstall them one
by one, install again, `rollback`, and compare registry, services, tasks, folders and shortcuts with a snapshot from before.

| | Where | Start |
|---|---|---|
| x64 | a GitHub Windows runner, one session without restarts | `gh workflow run build.yml --ref <branch> -f install_x64=true` |
| 32-bit | 32-bit Windows 10 in QEMU (`scripts/vm/run-vm.py`), restarts between the stages | `... -f install_x86_vm=true` |

`-f from_run=<run id>` tests the installers of an earlier run started by hand instead of building again.

The VM needs the repository secret `WIN10_X86_ISO_URL`, a direct link to a 32-bit Windows 10 ISO. The run's `report` artifact has
`failures.txt`, `diff-*.txt` (`info` lines do not fail the test), `install.log` and screenshots. The VM has no network and no
graphics card. `python3 scripts/vm/run-vm.py self-test` checks the VM script without Windows (`--accel tcg` outside Linux).

## Tests

- `cargo test --workspace` for the workspace, `cargo test` inside `plugins\rust-search` and `plugins\chrome-rs`.
- Plain `cargo test` at the root runs only the installer's extra test targets (see `docs/agents/gotchas.md`).
- Put logic that needs no Windows call in small pure modules with tests (examples: `plugins/topbar/src/pinmatch.rs`, `fit.rs`).
- Tests expect Russian texts: use `lang!()` / `en!()`.

## Look at a window

```powershell
powershell -ExecutionPolicy Bypass -File scripts\shot-window.ps1 rust-settings out.png
powershell -ExecutionPolicy Bypass -File scripts\shot-window.ps1 rust-explorer out.png C:\Windows
```

## Update an installed plugin (needs a person)

```powershell
powershell -ExecutionPolicy Bypass -File scripts\update-plugin.ps1 <rust-search|rtaskmgr-win32|topbar|rust-explorer|wiztree|photoview|rust-settings|debloat>
```

It rebuilds the plugins, refreshes `payload\` and runs `plugin-launcher update <plugin>` through `explorer.exe`. A UAC window opens:
the person presses Yes. Do not bypass UAC or change its settings. Afterwards:

1. Read the end of `%ProgramData%\plugin-launcher\install.log` (UTF-8). Success is `<plugin>: updated`; warnings follow `|`; failure is `ERROR`.
2. Check the process runs (`Get-Process topbar,reshell` and so on).
3. If there is no `updated` or there is an error, show the text to the person. Do not delete files or repair the registry yourself.

`update` is only for a plugin that is already installed. `install`, `uninstall` and `rollback` only on a direct request.

## Add a plugin

1. A crate in `plugins/` and a line in `members` of the root `Cargo.toml`.
2. A line in `payload.txt`.
3. A file in `src/install/` with the install and uninstall pair; save old values in the journal before changing anything.
4. An entry in `PLUGINS` (`src/main.rs`) and in `targets()` (`src/update/mod.rs`).
5. Texts through `t!`/`tf!`; mention the plugin in the READMEs.
