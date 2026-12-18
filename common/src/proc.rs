//! Process helpers on plain Win32, so nobody has to start PowerShell (30-60 MB and 0.3 s) just to list or end a process.
use std::{ffi::c_void, ptr::null_mut};
use windows_sys::Win32::{
    Foundation::{CloseHandle, INVALID_HANDLE_VALUE},
    System::{
        Diagnostics::{
            Debug::ReadProcessMemory,
            ToolHelp::{CreateToolhelp32Snapshot, PROCESSENTRY32W, Process32FirstW, Process32NextW, TH32CS_SNAPPROCESS},
        },
        Threading::{OpenProcess, TerminateProcess},
    },
};

/// Pointer size of this build. `cmdline` reads the target's native PEB, which has this layout when the build matches the
/// system (an x64 build sees the 64-bit PEB of a 32-bit program too). A 32-bit build on 64-bit Windows gets no PEB address
/// for a 64-bit process, and `cmdline` returns None.
const PTR: usize = size_of::<usize>();
/// PEB.ProcessParameters and RTL_USER_PROCESS_PARAMETERS.CommandLine: x64, else x86.
const PEB_PARAMS: usize = if PTR == 8 { 0x20 } else { 0x10 };
const PARAMS_CMDLINE: usize = if PTR == 8 { 0x70 } else { 0x40 };

/// Stops a 32-bit build that was started on 64-bit Windows (x64 or ARM64), before it changes anything: there its registry and System32
/// access goes to the 32-bit views (WOW6432Node, SysWOW64) and it cannot read a 64-bit process, so an install would change
/// the wrong keys. Says to take the x64 build (on stderr or the caller's console if there is one, else in a message box)
/// and exits with 1. The x64 build has nothing to check. Call it first in `main`.
pub fn require_native_arch() {
    #[cfg(target_pointer_width = "32")]
    unsafe {
        use windows_sys::Win32::{
            Foundation::HANDLE,
            System::{
                Console::{ATTACH_PARENT_PROCESS, AttachConsole, GetStdHandle, STD_ERROR_HANDLE},
                LibraryLoader::{GetModuleHandleW, GetProcAddress},
                Threading::{GetCurrentProcess, IsWow64Process},
            },
            UI::WindowsAndMessaging::{MB_ICONERROR, MessageBoxW},
        };
        let w = |s: &str| s.encode_utf16().chain([0]).collect::<Vec<u16>>();
        // IsWow64Process says "no" for an x86 program on ARM64 Windows. IsWow64Process2 (Windows 10 1511) knows that case too:
        // its process machine is 0 only for a native program. Found by name, so the exe still starts where it is missing.
        let foreign = match GetProcAddress(GetModuleHandleW(w("kernel32.dll").as_ptr()), c"IsWow64Process2".as_ptr().cast()) {
            Some(f) => {
                let f = std::mem::transmute::<_, unsafe extern "system" fn(HANDLE, *mut u16, *mut u16) -> i32>(f);
                let (mut process, mut native) = (0u16, 0u16);
                f(GetCurrentProcess(), &mut process, &mut native) != 0 && process != 0
            }
            None => {
                let mut wow = 0;
                IsWow64Process(GetCurrentProcess(), &mut wow) != 0 && wow != 0
            }
        };
        if !foreign {
            return;
        }
        let text = crate::t!(
            "Это 32-разрядная сборка WinRust, а Windows здесь 64-разрядная. Скачайте сборку x64.",
            "This is the 32-bit build of WinRust, and this Windows is 64-bit. Download the x64 build.",
            ja: "これは WinRust の 32 ビット版ですが、この Windows は 64 ビットです。x64 版をダウンロードしてください。",
            pt: "Esta é a versão de 32 bits do WinRust, e este Windows é de 64 bits. Baixe a versão x64.",
            zh: "这是 WinRust 的 32 位版本，而此 Windows 是 64 位。请下载 x64 版本。",
            cs: "Toto je 32bitové sestavení WinRust, ale tento systém Windows je 64bitový. Stáhněte si sestavení x64.",
            es: "Esta es la versión de 32 bits de WinRust y este Windows es de 64 bits. Descargue la versión x64.",
            de: "Dies ist die 32-Bit-Version von WinRust, dieses Windows ist aber 64-Bit. Laden Sie die x64-Version herunter.",
            fr: "Ceci est la version 32 bits de WinRust, et ce Windows est en 64 bits. Téléchargez la version x64.",
            tr: "Bu, WinRust'ın 32 bit sürümüdür; bu Windows ise 64 bit. x64 sürümünü indirin.",
            tw: "這是 WinRust 的 32 位元版本，而此 Windows 是 64 位元。請下載 x64 版本。",
            ko: "이것은 WinRust의 32비트 빌드이며, 이 Windows는 64비트입니다. x64 빌드를 다운로드하세요.",
        );
        // a console program, or a caller that redirected stderr: say it there. A windows-subsystem exe started from a console
        // (a script running `plugin-launcher install`) writes to that console; a message box would hang the script.
        let err = GetStdHandle(STD_ERROR_HANDLE);
        if !err.is_null() && err != INVALID_HANDLE_VALUE {
            crate::utf8_console();
            eprintln!("{text}");
        } else if AttachConsole(ATTACH_PARENT_PROCESS) != 0 {
            use std::io::Write;
            if let Ok(mut f) = std::fs::OpenOptions::new().write(true).open("CONOUT$") {
                let _ = writeln!(f, "{text}");
            }
        } else {
            MessageBoxW(null_mut(), w(text).as_ptr(), w("WinRust").as_ptr(), MB_ICONERROR);
        }
        std::process::exit(1);
    }
}

#[link(name = "ntdll")]
unsafe extern "system" {
    fn NtQueryInformationProcess(h: *mut c_void, class: u32, out: *mut c_void, len: u32, ret: *mut u32) -> i32;
}

/// Calls `f` with every running process (one snapshot).
fn each(mut f: impl FnMut(&PROCESSENTRY32W)) {
    unsafe {
        let s = CreateToolhelp32Snapshot(TH32CS_SNAPPROCESS, 0);
        if s == INVALID_HANDLE_VALUE {
            return;
        }
        let mut e: PROCESSENTRY32W = std::mem::zeroed();
        e.dwSize = size_of::<PROCESSENTRY32W>() as u32;
        let mut ok = Process32FirstW(s, &mut e) != 0;
        while ok {
            f(&e);
            ok = Process32NextW(s, &mut e) != 0;
        }
        CloseHandle(s);
    }
}

/// `(pid, exe name)` of every running process.
pub fn list() -> Vec<(u32, String)> {
    let mut v = vec![];
    each(|e| {
        let n = e.szExeFile.iter().position(|&c| c == 0).unwrap_or(e.szExeFile.len());
        v.push((e.th32ProcessID, String::from_utf16_lossy(&e.szExeFile[..n])));
    });
    v
}

/// Pids of the running processes that one of `parents` started.
pub fn children(parents: &[u32]) -> Vec<u32> {
    let mut v = vec![];
    if !parents.is_empty() {
        each(|e| if parents.contains(&e.th32ParentProcessID) { v.push(e.th32ProcessID) });
    }
    v
}

/// Exe file name of one process (`SearchHost.exe`), without a snapshot of all of them. None when it cannot be opened.
pub fn exe_name(pid: u32) -> Option<String> {
    exe_path(pid).map(|path| path.rsplit('\\').next().unwrap_or("").to_string())
}

/// Full path of the exe of one process. None when it cannot be opened.
pub fn exe_path(pid: u32) -> Option<String> {
    use windows_sys::Win32::System::Threading::{PROCESS_QUERY_LIMITED_INFORMATION, QueryFullProcessImageNameW};
    unsafe {
        let h = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, 0, pid);
        if h.is_null() {
            return None;
        }
        let (mut b, mut n) = ([0u16; 520], 520u32);
        let ok = QueryFullProcessImageNameW(h, 0, b.as_mut_ptr(), &mut n) != 0;
        CloseHandle(h);
        ok.then(|| String::from_utf16_lossy(&b[..n as usize]))
    }
}

/// Ends every process started from the exe at `path`. By path, not by name: `taskkill /im wiztree.exe` also ends the real
/// WizTree (its 32-bit exe is WizTree.exe), and names are no proof of anything. Returns how many were ended.
pub fn kill_exe(path: &std::path::Path) -> usize {
    let want = path.to_string_lossy().to_lowercase();
    let Some(name) = path.file_name().map(|n| n.to_string_lossy().into_owned()) else { return 0 };
    let hits: Vec<u32> = pids(&name).into_iter().filter(|&p| exe_path(p).is_some_and(|e| e.to_lowercase() == want)).collect();
    hits.iter().for_each(|&p| kill(p));
    hits.len()
}

/// Pids of the processes with this exe name (case-insensitive, e.g. `explorer.exe`).
pub fn pids(name: &str) -> Vec<u32> {
    list().into_iter().filter(|(_, n)| n.eq_ignore_ascii_case(name)).map(|p| p.0).collect()
}

/// The command line of a process of the same user, read from its PEB. None when it cannot be opened.
pub fn cmdline(pid: u32) -> Option<String> {
    unsafe {
        let h = OpenProcess(0x0410, 0, pid); // QUERY_INFORMATION | VM_READ
        if h.is_null() {
            return None;
        }
        let read = |addr: usize, buf: *mut c_void, n: usize| ReadProcessMemory(h, addr as *const c_void, buf, n, null_mut()) != 0;
        let r = (|| {
            let mut pbi = [0usize; 6]; // PROCESS_BASIC_INFORMATION: [1] = PebBaseAddress
            if NtQueryInformationProcess(h, 0, pbi.as_mut_ptr().cast(), size_of_val(&pbi) as u32, null_mut()) != 0 || pbi[1] == 0 {
                return None;
            }
            let mut params = 0usize; // PEB.ProcessParameters
            if !read(pbi[1] + PEB_PARAMS, (&mut params as *mut usize).cast(), PTR) {
                return None;
            }
            let mut us = [0u8; 2 * PTR]; // RTL_USER_PROCESS_PARAMETERS.CommandLine, a UNICODE_STRING
            if !read(params + PARAMS_CMDLINE, us.as_mut_ptr().cast(), us.len()) {
                return None;
            }
            let (len, buf) = crate::utf16::unicode_string(&us, PTR)?;
            let buf = buf as usize;
            let mut w = vec![0u16; len / 2];
            if !read(buf, w.as_mut_ptr().cast(), len) {
                return None;
            }
            Some(String::from_utf16_lossy(&w))
        })();
        CloseHandle(h);
        r
    }
}

pub fn kill(pid: u32) {
    unsafe {
        let h = OpenProcess(1, 0, pid); // PROCESS_TERMINATE
        if !h.is_null() {
            TerminateProcess(h, 1);
            CloseHandle(h);
        }
    }
}

/// An explorer.exe started with no path: the one that runs as the shell. Folder windows (started with a path) and the COM host
/// (`/factory ... -Embedding`) are other explorer.exe processes and must stay.
fn is_shell_cmdline(c: &str) -> bool {
    let mut s = c.trim_end().to_ascii_lowercase();
    // Switches Windows adds to the shell's own start (#512: /LOADSAVEDWINDOWS after a restart).
    while let Some(r) = ["/nouaccheck", "/loadsavedwindows"].iter().find_map(|f| s.strip_suffix(f)) {
        if !r.ends_with(char::is_whitespace) {
            return false;
        }
        s = r.trim_end().to_string();
    }
    s.strip_suffix('"').unwrap_or(&s).ends_with("explorer.exe")
}

/// Pids of the explorer.exe processes that are a shell.
pub fn shell_explorers() -> Vec<u32> {
    pids("explorer.exe").into_iter().filter(|&p| cmdline(p).is_some_and(|c| is_shell_cmdline(&c))).collect()
}

/// How many shell Explorers were ended.
pub fn kill_shell_explorers() -> usize {
    let v = shell_explorers();
    v.iter().for_each(|&p| kill(p));
    v.len()
}

/// Whether this process runs with an elevated (administrator) token.
pub fn elevated() -> bool {
    use windows_sys::Win32::{Security::{GetTokenInformation, TOKEN_ELEVATION, TOKEN_QUERY, TokenElevation}, System::Threading::{GetCurrentProcess, OpenProcessToken}};
    let (mut t, mut e, mut n) = (null_mut(), TOKEN_ELEVATION { TokenIsElevated: 0 }, 0u32);
    unsafe {
        if OpenProcessToken(GetCurrentProcess(), TOKEN_QUERY, &mut t) == 0 {
            return false;
        }
        let ok = GetTokenInformation(t, TokenElevation, &mut e as *mut _ as _, size_of::<TOKEN_ELEVATION>() as u32, &mut n);
        CloseHandle(t);
        ok != 0 && e.TokenIsElevated != 0
    }
}

/// Starts Explorer as the shell with the user's normal token. From an elevated caller (the installer's uninstall, the bar)
/// that is the session's own token (`launch`): under the old `runas /trustlevel` one Explorer was a shell that never showed
/// a Store app, so after uninstalling WinRust Start and Settings did not open until a restart.
pub fn start_shell_explorer() -> std::io::Result<()> {
    // rs-shell's stand-in shell (#242) would keep the shell window and stop Explorer from taking the desktop (#498)
    pids("ShellAppRuntime.exe").into_iter().for_each(kill);
    crate::launch::executable_args(std::path::Path::new(r"C:\Windows\explorer.exe"), &[]).then_some(()).ok_or_else(|| std::io::Error::other("explorer.exe was not started"))
}

#[cfg(test)]
mod tests {
    use super::is_shell_cmdline;

    #[test]
    fn only_a_bare_explorer_is_the_shell() {
        assert!(is_shell_cmdline(r"C:\Windows\explorer.exe"));
        assert!(is_shell_cmdline(r#""C:\Windows\explorer.exe""#));
        assert!(is_shell_cmdline(r#""C:\Windows\EXPLORER.EXE" /NoUACCheck "#));
        assert!(is_shell_cmdline(r"C:\Windows\explorer.exe /LOADSAVEDWINDOWS"));
        assert!(is_shell_cmdline(r"C:\Windows\explorer.exe /NoUACCheck /LOADSAVEDWINDOWS"));
        assert!(!is_shell_cmdline(r"C:\Windows\explorer.exe C:\Users"));
        assert!(!is_shell_cmdline(r"C:\Windows\explorer.exe /factory,{5BD95610-9434-43C2-886C-57852CC8A120} -Embedding"));
        assert!(!is_shell_cmdline(r"C:\Windows\explorer.exe ms-settings:"));
    }

    #[test]
    fn lists_own_process() {
        let me = std::process::id();
        assert!(super::list().iter().any(|(p, _)| *p == me));
        assert!(super::cmdline(me).is_some_and(|c| !c.is_empty()));
        let name = super::exe_name(me).unwrap();
        assert!(name.to_lowercase().ends_with(".exe") && !name.contains('\\'), "{name}");
        assert!(super::list().iter().any(|(p, n)| *p == me && n.eq_ignore_ascii_case(&name)));
    }

    #[test]
    fn lists_the_children_of_a_process() {
        let mut child = std::process::Command::new("cmd").args(["/c", "ping -n 30 127.0.0.1 >nul"]).spawn().unwrap();
        let kids = super::children(&[std::process::id()]);
        let _ = child.kill();
        let _ = child.wait();
        assert!(kids.contains(&child.id()), "{kids:?}");
        assert!(super::children(&[]).is_empty());
    }
}
