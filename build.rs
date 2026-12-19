use std::{env, fs, path::Path};

fn main() {
    println!("cargo:rerun-if-changed=app.rc");
    println!("cargo:rerun-if-changed=app.ico");
    println!("cargo:rerun-if-changed=app.manifest");
    println!("cargo:rerun-if-changed=payload.txt");
    embed_resource::compile("app.rc", embed_resource::NONE).manifest_required().unwrap();

    // payload.txt -> `const PAYLOAD: [(&str, &[u8]); N]` with every listed exe from payload\ embedded.
    // The 32-bit installer takes them from payload\x86 (scripts\build-plugins.ps1 -Arch x86), so the two builds never mix.
    let root = env::var("CARGO_MANIFEST_DIR").unwrap();
    let (sub, machine, flag) = match env::var("CARGO_CFG_TARGET_ARCH").unwrap().as_str() {
        "x86" => ("x86", 0x014c, " -Arch x86"),
        "aarch64" => ("", 0xaa64, ""),
        _ => ("", 0x8664, ""),
    };
    let dir = Path::new(&root).join("payload").join(sub);
    let list = fs::read_to_string(Path::new(&root).join("payload.txt")).expect("payload.txt");
    let names: Vec<&str> = list.lines().map(str::trim).filter(|l| !l.is_empty() && !l.starts_with('#')).map(|l| l.split('=').next().unwrap().trim()).collect();
    let mut code = format!("pub(crate) const PAYLOAD: [(&str, &[u8]); {}] = [\n", names.len());
    for n in &names {
        let p = dir.join(n);
        assert!(p.is_file(), r"{} is missing: run scripts\build-all.ps1{flag} (or scripts\build-plugins.ps1{flag}) first", p.display());
        // an exe of the other architecture would install and then not start (x64 on 32-bit Windows) or be refused by its own check
        assert!(pe_machine(&p) == Some(machine), r"{} is not built for this target: run scripts\build-plugins.ps1{flag}", p.display());
        println!("cargo:rerun-if-changed={}", p.display());
        code += &format!("    ({n:?}, include_bytes!({:?})),\n", p.display().to_string());
    }
    fs::write(Path::new(&env::var("OUT_DIR").unwrap()).join("payload.rs"), code + "];\n").unwrap();
}

/// The Machine field of an exe's PE header (0x8664 x64, 0x014c x86). None when the file is not a PE image.
fn pe_machine(p: &Path) -> Option<u16> {
    let b = fs::read(p).ok()?;
    let pe = u32::from_le_bytes(b.get(0x3c..0x40)?.try_into().ok()?) as usize;
    let head = b.get(pe..pe.checked_add(6)?)?; // the signature, then Machine
    head.starts_with(b"PE\0\0").then(|| u16::from_le_bytes([head[4], head[5]]))
}
