"""SIITec GPU bridge, our side: run OWLv2 on a friend's NVIDIA GPU over SSH (through Tailscale) and bring the
candidates back, so my_filter, sweeps and scoring keep running here on the CPU.
The friend sets up their machine with friend/SIITEC_GPU_BRIDGE.bat (menu 1) and sends us its Tailscale IP.
Needs $SIITEC_WORK (picture sets, analysis/) and $SIITEC_ORG (the organizer's round1 repo with siitec_owl.py).

usage: python bridge.py                          menu
       python bridge.py connect 100.x.y.z         save the address as SSH host 'siitec-gpu', then check it
       python bridge.py check                     GPU, Python and torch on the friend's machine
       python bridge.py install                   Python + torch there, the organizer code and the picture sets (once)
       python bridge.py cands FOLDER [--sets train,rot,var] [--modes fp32,fp16]
                                                  OWLv2 candidates for FOLDER/prompts.txt, copied into $SIITEC_WORK/analysis
       python bridge.py run "POWERSHELL COMMAND"  one command there
       python bridge.py push LOCAL [REMOTE]  |  pull REMOTE [LOCAL]  |  shell"""
import base64, hashlib, json, os, shutil, subprocess, sys, tempfile, zipfile
from pathlib import Path

HOST = "siitec-gpu"
HERE = Path(__file__).resolve().parent
KEY = Path.home() / ".ssh" / "siitec_gpu_ed25519"
SSH_CONFIG = Path.home() / ".ssh" / "config"
WORK = Path(os.environ.get("SIITEC_WORK", "C:/Users/zcban/siitec-work"))
ORG = Path(os.environ.get("SIITEC_ORG", "C:/Users/zcban/siitec-org"))
SETS = ("train", "rot", "var")
WIN_SSH = Path(os.environ.get("WINDIR", "C:/Windows")) / "System32" / "OpenSSH"


def tool(name):
    p = WIN_SSH / f"{name}.exe"
    return str(p) if p.exists() else (shutil.which(name) or sys.exit(f"{name} not found: install the Windows OpenSSH client"))


def ssh(*cmd, check=True, interactive=False):
    args = [tool("ssh")] + (["-t"] if interactive else ["-o", "BatchMode=yes"]) + [HOST] + list(cmd)
    r = subprocess.run(args)
    if check and r.returncode != 0:
        sys.exit(f"remote command failed ({r.returncode})" + ("" if "-EncodedCommand" in cmd else f": {' '.join(cmd)}"))
    return r.returncode


def ps(command, check=True):
    # the remote login shell is cmd.exe, which would split on & | < >, so the command travels base64-encoded
    enc = base64.b64encode(("$ProgressPreference = 'SilentlyContinue'; " + command).encode("utf-16-le")).decode()
    return ssh("powershell", "-NoProfile", "-ExecutionPolicy", "Bypass", "-EncodedCommand", enc, check=check)


def scp(src, dst, recursive=False):
    args = [tool("scp"), "-o", "BatchMode=yes", "-q"] + (["-r"] if recursive else []) + [str(src), str(dst)]
    if subprocess.run(args).returncode != 0:
        sys.exit(f"copy failed: {src} -> {dst}")


def remote_mkdir(*dirs):
    ps("; ".join(f"New-Item -ItemType Directory -Force (Join-Path $HOME '{d}') | Out-Null" for d in dirs))


def connect(address):
    if not KEY.exists():
        sys.exit(f"no key at {KEY}")
    if not address or " " in address:
        sys.exit("give the friend's Tailscale IP, e.g. 100.101.102.103")
    block = (f"# siitec-bridge begin\nHost {HOST}\n    HostName {address}\n    User siitec\n    IdentityFile {KEY.as_posix()}\n"
             f"    IdentitiesOnly yes\n    StrictHostKeyChecking accept-new\n    ServerAliveInterval 30\n# siitec-bridge end\n")
    text = SSH_CONFIG.read_text(encoding="utf-8") if SSH_CONFIG.exists() else ""
    start, end = text.find("# siitec-bridge begin"), text.find("# siitec-bridge end")
    if start >= 0 and end > start:
        text = text[:start] + text[end + len("# siitec-bridge end\n"):]
    SSH_CONFIG.parent.mkdir(exist_ok=True)
    SSH_CONFIG.write_text(block + text, encoding="utf-8")
    print(f"saved host {HOST} -> {address} in {SSH_CONFIG}")
    check()


def check():
    ps("whoami; nvidia-smi --query-gpu=name,driver_version,memory.total --format=csv,noheader; "
       "$py = Join-Path $HOME 'siitec\\python\\python.exe'; "
       "if (Test-Path $py) { & $py -c \"import torch; ok = torch.cuda.is_available(); print('torch', torch.__version__, 'cuda', ok, torch.cuda.get_device_name(0) if ok else '')\" } "
       "else { 'Python not installed yet: run  python bridge.py install' }")


def install():
    remote_mkdir("siitec/tools", "siitec/org", "siitec/prompts", "siitec/out")
    for f in (HERE / "remote").iterdir():
        scp(f, f"{HOST}:siitec/tools/{f.name}")
    for f in ("siitec_owl.py", "siitec_ui.py"):
        scp(ORG / f, f"{HOST}:siitec/org/{f}")
    with tempfile.TemporaryDirectory() as tmp:
        z = Path(tmp) / "sets.zip"
        with zipfile.ZipFile(z, "w", zipfile.ZIP_STORED) as zf:
            for s in SETS:
                d = WORK / f"siitec_round1_{s}"
                for p in d.rglob("*"):
                    if p.is_file():
                        zf.write(p, p.relative_to(WORK))
        print(f"uploading picture sets ({z.stat().st_size / 1e6:.0f} MB)")
        scp(z, f"{HOST}:siitec/sets.zip")
    ssh("powershell", "-NoProfile", "-ExecutionPolicy", "Bypass", "-File", "siitec/tools/remote_install.ps1")


def prompts_tag(folder):
    return hashlib.sha1((folder / "prompts.txt").read_bytes().replace(b"\r\n", b"\n")).hexdigest()[:10]


def place(src, dst):
    """copy into analysis/ for offline_sim.py / test_set.py, but never over candidates that are already there"""
    if dst.exists():
        print(f"  kept the existing {dst.name} (the friend's copy stays in {src.parent})")
    else:
        shutil.copyfile(src, dst)
        print(f"  -> {dst}")


def cands(folder, sets="train,rot,var", modes="fp32,fp16"):
    folder = Path(folder).resolve()
    tag = prompts_tag(folder)
    name = f"{folder.name}_{tag}"
    remote_mkdir(f"siitec/prompts/{name}")
    scp(folder / "prompts.txt", f"{HOST}:siitec/prompts/{name}/prompts.txt")
    ssh("powershell", "-NoProfile", "-ExecutionPolicy", "Bypass", "-File", "siitec/tools/remote_cands.ps1",
        "-Name", name, "-Sets", sets, "-Modes", modes)
    local = WORK / "analysis" / "remote" / name
    local.mkdir(parents=True, exist_ok=True)
    for s in sets.split(","):
        for m in modes.split(","):
            f = f"{s}{'_16' if m == 'fp16' else ''}.json"
            scp(f"{HOST}:siitec/out/{name}/{f}", local / f)
    analysis = WORK / "analysis"
    for suf in ["" if m == "fp32" else "_16" for m in modes.split(",")]:
        parts = [local / f"{s}{suf}.json" for s in ("train", "rot")]
        if all(p.exists() for p in parts):
            merged = {}
            for p in parts:
                merged.update(json.load(open(p)))
            m = local / f"cands_{tag}{suf}.json"
            json.dump(merged, open(m, "w"))
            place(m, analysis / f"cands_{tag}{suf}.json")
        if (local / f"var{suf}.json").exists():
            place(local / f"var{suf}.json", analysis / f"var_cands_{tag}{suf}.json")
    print(f"done. score in the team repo with:  python round1/tools/offline_sim.py {folder}")
    print(f"                                 and:  python round1/tools/test_set.py {WORK / 'siitec_round1_var'} {analysis / f'var_cands_{tag}.json'} {folder}")


def menu():
    items = [("connect (Tailscale IP ของเครื่องเพื่อน)", lambda: connect(input("IP: ").strip())),
             ("check (ดู GPU เครื่องเพื่อน)", check),
             ("install (ลง Python + torch + ภาพ ครั้งแรกครั้งเดียว)", install),
             ("cands (ให้ OWLv2 หากรอบจาก prompts.txt ของโฟลเดอร์)", lambda: cands(input("โฟลเดอร์ (มี prompts.txt): ").strip().strip('"'))),
             ("shell (เปิด PowerShell บนเครื่องเพื่อน)", lambda: ssh("powershell", "-NoLogo", interactive=True, check=False))]
    while True:
        print("\n=== SIITec GPU bridge (ฝั่งเรา) ===")
        for i, (label, _) in enumerate(items, 1):
            print(f"  {i}  {label}")
        print("  0  ออก")
        c = input("เลือก: ").strip()
        if c == "0":
            return
        if c.isdigit() and 1 <= int(c) <= len(items):
            try:
                items[int(c) - 1][1]()
            except SystemExit as e:
                print(e)


def main(argv):
    if not argv:
        return menu()
    cmd, rest = argv[0], argv[1:]
    opts = {rest[i][2:]: rest[i + 1] for i in range(len(rest) - 1) if rest[i].startswith("--")}
    pos = [a for i, a in enumerate(rest) if not a.startswith("--") and (i == 0 or not rest[i - 1].startswith("--"))]
    if cmd == "connect" and pos:
        connect(pos[0])
    elif cmd == "check":
        check()
    elif cmd == "install":
        install()
    elif cmd == "cands" and pos:
        cands(pos[0], opts.get("sets", "train,rot,var"), opts.get("modes", "fp32,fp16"))
    elif cmd == "run" and pos:
        ps(" ".join(pos))
    elif cmd == "push" and pos:
        scp(pos[0], f"{HOST}:{pos[1] if len(pos) > 1 else 'siitec/'}", recursive=Path(pos[0]).is_dir())
    elif cmd == "pull" and pos:
        scp(f"{HOST}:{pos[0]}", pos[1] if len(pos) > 1 else ".", recursive=True)
    elif cmd == "shell":
        ssh("powershell", "-NoLogo", interactive=True, check=False)
    else:
        print(__doc__)


if __name__ == "__main__":
    main(sys.argv[1:])
