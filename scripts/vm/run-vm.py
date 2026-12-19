#!/usr/bin/env python3
"""Installs 32-bit Windows 10 in a throwaway QEMU VM and lets guest.ps1 test the 32-bit installer in it.

  run-vm.py media --wiminfo info.txt --installer plugin-launcher.exe --cd test.iso [--plugins "topbar photoview"]
  run-vm.py run --iso win10-x86.iso --cd test.iso --work DIR --out DIR [--minutes 150] [--accel kvm]
  run-vm.py self-test

`media` writes the second CD: the answers for Windows Setup, guest.ps1 and the installer. `run` boots both, reads COM1 (the
protocol is at the top of guest.ps1), takes the screenshots and exits with 0 only when the guest reports `WR-DONE pass`.
Only the Python standard library, qemu and xorriso. Used by .github/workflows/vm-x86.yml.
"""
import argparse, base64, binascii, json, pathlib, re, shutil, socket, struct, subprocess, sys, tempfile, time
from xml.sax.saxutils import escape

HERE = pathlib.Path(__file__).resolve().parent
# No `debloat` and `purge`: one changes much more of Windows than guest.ps1 compares, the other removes apps for good.
PLUGINS = "rust-search rtaskmgr-win32 topbar rust-explorer wiztree photoview rust-settings rust-explorer-app wintools"
# Setup asks for a key on a retail ISO. These are Microsoft's generic keys: they pick the edition and do not activate Windows.
SETUP_KEYS = {"Professional": "VK7JG-NPHTM-C97JM-9MPGT-3V66T"}


# ---------- the CD ----------

def images(text):
    """`wiminfo install.wim` -> one dict per image."""
    out = []
    for line in text.splitlines():
        m = re.match(r"([A-Za-z ]+?):\s+(.*\S)", line)
        if not m:
            continue
        key, value = m.groups()
        if key == "Index":
            out.append({})
        if out:
            out[-1][key] = value
    return out


def pick(text):
    """The image to install: 32-bit, Pro before Enterprise before anything else."""
    x86 = [i for i in images(text) if i.get("Architecture") == "x86"]
    if not x86:
        sys.exit("this ISO has no 32-bit Windows (architectures: %s)" % (sorted({i.get("Architecture", "?") for i in images(text)}) or "none"))
    rank = lambda i: (0 if i.get("Edition ID") == "Professional" else 1 if i.get("Edition ID", "").startswith("Enterprise") else 2, int(i["Index"]))
    return min(x86, key=rank)


def answers(image):
    key = SETUP_KEYS.get(image.get("Edition ID"))
    # an evaluation or volume ISO asks for none
    xml = "<ProductKey>%s<WillShowUI>OnError</WillShowUI></ProductKey>" % ("<Key>%s</Key>" % key if key else "")
    t = (HERE / "autounattend.xml").read_text(encoding="utf-8")
    for name, value in {"@LANG@": escape(image.get("Default Language", "en-US")), "@INDEX@": escape(image["Index"]), "@KEY@": xml}.items():
        t = t.replace(name, value)
    return t


def media(a):
    names = (a.plugins or PLUGINS).split()
    bad = [n for n in names if not re.fullmatch(r"[a-z0-9][a-z0-9-]*", n)]
    if bad or not names:
        sys.exit("not a plugin name: %s" % bad)
    image = pick(pathlib.Path(a.wiminfo).read_text(encoding="utf-8", errors="replace"))
    print("image %s: %s (%s, %s, build %s)" % tuple(image.get(k, "?") for k in ("Index", "Name", "Edition ID", "Default Language", "Build")))
    with tempfile.TemporaryDirectory() as d:
        d = pathlib.Path(d)
        (d / "autounattend.xml").write_text(answers(image), encoding="utf-8")
        (d / "plugins.txt").write_text(" ".join(names) + "\n")
        shutil.copy(HERE / "guest.ps1", d)
        shutil.copy(a.installer, d / "plugin-launcher.exe")
        subprocess.run(["xorriso", "-as", "mkisofs", "-quiet", "-J", "-r", "-V", "WRTEST", "-o", a.cd, str(d)], check=True)


# ---------- the VM ----------

class Qmp:
    """QEMU's control socket: screenshots and the end."""
    def __init__(self, path):
        self.s = socket.socket(socket.AF_UNIX)
        self.s.settimeout(20)
        self.s.connect(str(path))
        self.f = self.s.makefile("rw")
        self.f.readline()
        self.do("qmp_capabilities")

    def do(self, command, **args):
        self.f.write(json.dumps({"execute": command, "arguments": args}) + "\n")
        self.f.flush()
        while True:
            line = self.f.readline()
            if not line:
                raise OSError("QEMU closed its control socket")
            r = json.loads(line)
            if "error" in r:
                raise OSError(r["error"]["desc"])
            if "return" in r:
                return r["return"]

    def shot(self, path):
        try:
            self.do("screendump", filename=str(path), format="png")
        except OSError as e:
            print("no screenshot: %s" % e, flush=True)


class Guest:
    """Takes the guest's lines apart (protocol: guest.ps1)."""
    def __init__(self, out, shot):
        self.out, self.shot, self.rest, self.file, self.verdict, self.lines = out, shot, b"", None, None, 0

    def feed(self, data):
        *lines, self.rest = (self.rest + data).split(b"\n")
        for raw in lines:
            self.line(raw.decode("utf-8", "replace").strip("\r\0 "))

    def line(self, s):
        self.lines += 1
        if self.file and not s.startswith("WR-"):
            self.file[1].append(s)
            return
        word, _, rest = s.partition(" ")
        safe = re.sub(r"[^A-Za-z0-9._-]", "_", rest).lstrip(".") or "unnamed"
        if word == "WR-LOG":
            print(rest, flush=True)
        elif word == "WR-SHOT":
            self.shot(safe)
        elif word == "WR-FILE":
            self.file = (safe, [])
        elif word == "WR-END" and self.file:
            name, body = self.file
            self.file = None
            try:
                (self.out / name).write_bytes(base64.b64decode("".join(body), validate=True))
            except binascii.Error as e:
                print("%s arrived damaged: %s" % (name, e), flush=True)
        elif word == "WR-DONE":
            self.verdict = rest


def qemu_args(a, work):
    hyperv = ",hv_relaxed,hv_vapic,hv_spinlocks=0x1fff,hv_time" if a.accel == "kvm" else ""
    return [a.qemu, "-accel", a.accel, "-cpu", ("host" if a.accel == "kvm" else "max") + hyperv, "-machine", "q35",
            "-smp", "4,sockets=1,cores=4", "-m", "3072", "-rtc", "base=utc", "-vga", "std", "-display", "none", "-nic", "none",
            "-usb", "-device", "usb-tablet", "-serial", "file:%s" % (work / "serial.log"),
            "-qmp", "unix:%s,server=on,wait=off" % (work / "qmp"),
            # the empty disk first: it does not boot, so the CD does; after Setup copied Windows the disk boots by itself
            "-drive", "file=%s,if=none,id=hd,format=qcow2,cache=unsafe" % (work / "disk.qcow2"), "-device", "ide-hd,drive=hd,bus=ide.0,bootindex=1",
            "-drive", "file=%s,if=none,id=win,format=raw,media=cdrom,readonly=on" % a.iso, "-device", "ide-cd,drive=win,bus=ide.1,bootindex=2",
            "-drive", "file=%s,if=none,id=wr,format=raw,media=cdrom,readonly=on" % a.cd, "-device", "ide-cd,drive=wr,bus=ide.2"]


def run(a):
    work, out = pathlib.Path(a.work).resolve(), pathlib.Path(a.out).resolve()
    work.mkdir(parents=True, exist_ok=True)
    (out / "timeline").mkdir(parents=True, exist_ok=True)
    serial = work / "serial.log"
    serial.write_bytes(b"")
    (work / "qmp").unlink(missing_ok=True)
    subprocess.run(["qemu-img", "create", "-q", "-f", "qcow2", str(work / "disk.qcow2"), "48G"], check=True)
    vm = subprocess.Popen(qemu_args(a, work))
    try:
        for _ in range(100):
            if (work / "qmp").exists() or vm.poll() is not None:
                break
            time.sleep(0.1)
        if vm.poll() is not None:
            sys.exit("QEMU did not start (exit code %s)" % vm.returncode)
        qmp = Qmp(work / "qmp")
        guest = Guest(out, lambda name: qmp.shot(out / ("%s.png" % name)))
        start = heard = picture = time.monotonic()
        with open(serial, "rb") as f:
            while guest.verdict is None:
                ended = vm.poll() is not None # before reading: what the guest wrote last is still read
                data = f.read()
                now = time.monotonic()
                if data:
                    heard = now
                    guest.feed(data)
                    continue
                if ended:
                    sys.exit("the VM ended before the test did")
                if now - picture >= a.picture:
                    picture = now
                    qmp.shot(out / "timeline" / ("%03d-min.png" % ((now - start) / 60)))
                if now - start > a.minutes * 60:
                    qmp.shot(out / "timeout.png")
                    sys.exit("not finished after %s minutes: see timeout.png" % a.minutes)
                if now - heard > a.silent * 60:
                    qmp.shot(out / "silent.png")
                    sys.exit("no word from the guest for %s minutes (%s): see silent.png" % (a.silent, "Windows Setup is stuck" if not guest.lines else "a stage is stuck"))
                time.sleep(0.5)
        print("the guest says: %s (%d minutes)" % (guest.verdict, (time.monotonic() - start) / 60))
        return 0 if guest.verdict == "pass" else 1
    finally:
        if vm.poll() is None:
            vm.terminate()
            try:
                vm.wait(30)
            except subprocess.TimeoutExpired:
                vm.kill()


# ---------- self-test ----------

INFO = """Index:                  %d
Name:                   Windows 10 %s
Architecture:           %s
Edition ID:             %s
Default Language:       zh-CN

"""


def boot_cd(path, text):
    """A CD whose boot sector writes `text` to COM1 and halts: it stands in for Windows when the plumbing is tested."""
    asm = bytearray()
    asm += b"\xfa\x31\xc0\x8e\xd8"                  # cli; xor ax,ax; mov ds,ax
    asm += b"\xbe\x00\x7d"                          # mov si,0x7d00 (the text, 256 bytes into the sector)
    loop = len(asm)
    asm += b"\xba\xfd\x03\xec\xa8\x20\x74\xfb"      # mov dx,0x3fd; wait: in al,dx; test al,0x20; jz wait
    asm += b"\xac\x84\xc0\x74\x06"                  # lodsb; test al,al; jz halt
    asm += b"\xba\xf8\x03\xee"                      # mov dx,0x3f8; out dx,al
    asm += b"\xeb" + struct.pack("b", loop - (len(asm) + 2))
    asm += b"\xf4\xeb\xfd"                          # halt: hlt; jmp halt
    body = bytes(asm).ljust(256, b"\0") + text.encode() + b"\0"
    with tempfile.TemporaryDirectory() as d:
        (pathlib.Path(d) / "boot.bin").write_bytes(body.ljust(2048, b"\0"))
        subprocess.run(["xorriso", "-as", "mkisofs", "-quiet", "-o", str(path), "-b", "boot.bin", "-no-emul-boot", "-boot-load-size", "4", d], check=True)


def self_test(a):
    import xml.dom.minidom
    both = INFO % (1, "Home", "x86", "Core") + INFO % (2, "Pro", "x86", "Professional")
    assert pick(both)["Index"] == "2"
    assert pick(INFO % (1, "Enterprise Evaluation", "x86", "EnterpriseEval"))["Name"] == "Windows 10 Enterprise Evaluation"
    try:
        pick(INFO % (1, "Pro", "x86_64", "Professional"))
        raise AssertionError("an x64 ISO was accepted")
    except SystemExit:
        pass
    for text in both, INFO % (1, "Enterprise Evaluation", "x86", "EnterpriseEval"):
        t = answers(pick(text))
        xml.dom.minidom.parseString(t.encode())
        assert "@" not in re.sub(r"<!--.*?-->", "", t, flags=re.S) and "zh-CN" in t
    (HERE / "guest.ps1").read_bytes().decode("ascii") # PowerShell 5.1 would read anything else in the local code page
    with tempfile.TemporaryDirectory(prefix="wr") as d:
        d = pathlib.Path(d)
        blob = base64.b64encode(b"hello").decode()
        for verdict, code in ("pass", 0), ("fail", 1):
            boot_cd(d / "boot.iso", "WR-LOG from the VM\nWR-SHOT one\nWR-FILE ../a.txt\n%s\nWR-END\nWR-DONE %s\n" % (blob, verdict))
            v = argparse.Namespace(**{**vars(a), "iso": d / "boot.iso", "cd": d / "boot.iso", "work": d / "w", "out": d / verdict, "minutes": 2, "silent": 1, "picture": 60})
            assert run(v) == code
            assert [p.read_bytes() for p in (d / verdict).glob("*a.txt")] == [b"hello"]
            assert (d / verdict / "one.png").read_bytes()[:4] == b"\x89PNG"
        boot_cd(d / "boot.iso", "WR-LOG and then silence\n")
        try:
            run(argparse.Namespace(**{**vars(v), "out": d / "silent", "silent": 0.05}))
            raise AssertionError("a silent guest was accepted")
        except SystemExit as e:
            assert "stuck" in str(e) and (d / "silent" / "silent.png").is_file()
    print("self-test: OK")


def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = p.add_subparsers(dest="cmd", required=True)
    m = sub.add_parser("media")
    for n in "wiminfo", "installer", "cd":
        m.add_argument("--" + n, required=True)
    m.add_argument("--plugins", default="")
    r = sub.add_parser("run")
    for n in "iso", "cd", "work", "out":
        r.add_argument("--" + n, required=True)
    r.add_argument("--minutes", type=float, default=150)
    r.add_argument("--silent", type=float, default=60, help="give up after so many minutes without a line from the guest")
    r.add_argument("--picture", type=float, default=60, help="seconds between two pictures of the timeline")
    t = sub.add_parser("self-test")
    for q in r, t:
        q.add_argument("--accel", default="kvm", choices=["kvm", "tcg"])
        q.add_argument("--qemu", default="qemu-system-x86_64")
    a = p.parse_args()
    sys.exit({"media": media, "run": run, "self-test": self_test}[a.cmd](a))


if __name__ == "__main__":
    main()
