"""SIITec GPU Bridge, our side: run jobs on friends' NVIDIA machines over SSH (through Tailscale), keep their Python env
identical to ours, and turn every error or warning there into an issue with a fix.

A machine is a name and an address: a friend's Tailscale IP, or 'local' for this computer. On each machine the work
happens in remote/agent.ps1 under one root folder (~\\siitec there, ~\\siitec-local here).

usage: python bridge.py machines | add NAME IP | remove NAME
       python bridge.py doctor NAME                 health check, printed as issues
       python bridge.py env NAME [--rebuild]        make NAME's env match the venv in the settings
       python bridge.py job NAME FOLDER "COMMAND" [--pull out]
       python bridge.py chat channels | create CHANNEL | read [CHANNEL] [--limit 30] [--json]
       python bridge.py chat send [CHANNEL] "TEXT" [--file PATH ...] [--name NAME] [--role ai]
       python bridge.py chat pull FILE_ID [DEST_DIR] | sync [NAME] | serve [--port 8765]
       python bridge.py fix NAME FIX                one of: """
import base64, datetime, hashlib, json, os, re, shutil, subprocess, sys, tarfile, tempfile, time, uuid
from dataclasses import dataclass, field
from pathlib import Path

HERE = Path(__file__).resolve().parent
if str(HERE) not in sys.path:
    sys.path.insert(0, str(HERE))
import chat
AGENT = HERE / "remote" / "agent.ps1"
FINGERPRINT = HERE / "remote" / "fingerprint.py"
KEY = Path.home() / ".ssh" / "siitec_gpu_ed25519"
SSH_CONFIG = Path.home() / ".ssh" / "config"
SETTINGS = Path.home() / ".siitec_bridge.json"
LOCAL_ROOT = Path.home() / "siitec-local"   # not under AppData: Store Python virtualizes writes there, PowerShell would not see them
WIN_SSH = Path(os.environ.get("WINDIR", "C:/Windows")) / "System32" / "OpenSSH"
NO_WINDOW = getattr(subprocess, "CREATE_NO_WINDOW", 0)
SKIP_DIRS = {".git", "__pycache__", ".venv", "venv", "node_modules", ".ipynb_checkpoints", ".mypy_cache", ".pytest_cache"}
TORCH_PKGS = ("torch", "torchvision", "torchaudio")


class BridgeError(Exception):
    pass


def tool(name):
    p = WIN_SSH / f"{name}.exe"
    if p.exists():
        return str(p)
    found = shutil.which(name)
    if not found:
        raise BridgeError(f"ไม่พบ {name}: ต้องมี OpenSSH Client ของ Windows")
    return found


# ---------------------------------------------------------------- settings and machines

@dataclass(frozen=True)
class Machine:
    name: str
    ip: str

    @property
    def local(self):
        return self.ip.strip().lower() == "local"

    @property
    def host(self):
        return f"siitec-{self.name}"


def default_chat_settings():
    return {
        "mode": "host",                               # "host" or "client"
        "server": f"127.0.0.1:{chat.DEFAULT_PORT}",   # host:port when mode == "client"
        "port": chat.DEFAULT_PORT,
        "name": os.environ.get("USERNAME") or os.environ.get("COMPUTERNAME") or "team",
        "key": "",
        "dir": str(Path.home() / "siitec-chat"),
        "sync_friends": True,
        "cursors": {},
    }


def load_settings():
    s = {"machines": [], "venv": str(Path.home() / "siitec-venv-gpu"), "runs": str(Path.home() / "siitec-runs"),
         "jobs": [], "job": {"folder": "", "command": "python main.py", "pull": "out", "split": False},
         "chat": default_chat_settings()}
    if SETTINGS.exists():
        try:
            saved = json.loads(SETTINGS.read_text(encoding="utf-8"))
            for k, v in saved.items():
                if k == "chat" and isinstance(v, dict):
                    c = default_chat_settings()
                    c.update({ck: cv for ck, cv in v.items() if ck in c})
                    if not isinstance(c.get("cursors"), dict):
                        c["cursors"] = {}
                    s["chat"] = c
                elif k in s:
                    s[k] = v
        except (json.JSONDecodeError, OSError):
            pass
    return s


def save_settings(s):
    SETTINGS.write_text(json.dumps(s, ensure_ascii=False, indent=1), encoding="utf-8")


def machines(s=None):
    return [Machine(m["name"], m["ip"]) for m in (s or load_settings())["machines"]]


def find_machine(name, s=None):
    for m in machines(s):
        if m.name == name:
            return m
    raise BridgeError(f"ไม่มีเครื่องชื่อ {name}")


def check_name(name):
    if not re.fullmatch(r"[A-Za-z0-9_-]{1,24}", name or ""):
        raise BridgeError("ชื่อเครื่องใช้ได้แค่ a-z 0-9 _ - ยาวไม่เกิน 24 ตัว")


def write_ssh_config(ms):
    """one marker block holding a Host entry per remote machine; rewritten whole, so it never goes stale"""
    text = SSH_CONFIG.read_text(encoding="utf-8") if SSH_CONFIG.exists() else ""
    text = re.sub(r"# siitec-bridge begin.*?# siitec-bridge end\n?", "", text, flags=re.S)
    hosts = "".join(f"Host {m.host}\n    HostName {m.ip.strip()}\n    User siitec\n    IdentityFile {KEY.as_posix()}\n"
                    f"    IdentitiesOnly yes\n    StrictHostKeyChecking accept-new\n    ServerAliveInterval 30\n"
                    f"    ConnectTimeout 10\n" for m in ms if not m.local and m.ip.strip())
    block = f"# siitec-bridge begin\n{hosts}# siitec-bridge end\n" if hosts else ""
    SSH_CONFIG.parent.mkdir(exist_ok=True)
    SSH_CONFIG.write_text(block + text.lstrip("\n"), encoding="utf-8")


def set_machines(s, ms):
    s["machines"] = [{"name": m.name, "ip": m.ip.strip()} for m in ms]
    save_settings(s)
    write_ssh_config(ms)


# ---------------------------------------------------------------- talking to a machine

@dataclass
class AgentResult:
    code: int
    data: dict = None
    error: str = ""
    flags: list = field(default_factory=list)


def _stream(args, on_line):
    p = subprocess.Popen(args, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, stdin=subprocess.DEVNULL, creationflags=NO_WINDOW)
    for raw in iter(p.stdout.readline, b""):
        on_line(raw.decode("utf-8", "replace").rstrip("\r\n"))
    return p.wait()


SSH_FAIL = [(r"Could not resolve hostname|Name or service not known", "หาเครื่องไม่เจอ: ตรวจ IP และ Tailscale ฝั่งเราว่าเปิดอยู่"),
            (r"timed out", "ต่อไม่ติด: เครื่องเพื่อนปิด หลับ หรือ Tailscale ไม่ได้เปิด"),
            (r"Connection refused", "เครื่องเพื่อนไม่ได้เปิด SSH: เพื่อนอาจกดหยุดชั่วคราว"),
            (r"Permission denied", "เครื่องเพื่อนไม่รับกุญแจเรา: ให้เพื่อนกดติดตั้งอีกครั้ง หรือ user siitec ถูกปิดอยู่"),
            (r"Host key verification failed|REMOTE HOST IDENTIFICATION HAS CHANGED", "กุญแจเครื่องเพื่อนเปลี่ยน (ลง Windows ใหม่?): ลบบรรทัดของ IP นั้นใน ~/.ssh/known_hosts")]


def ssh_problem(text):
    for pat, msg in SSH_FAIL:
        if re.search(pat, text, re.I):
            return msg
    return ""


_ready = set()


def ensure_agent(m):
    if m in _ready:
        return
    if m.local:
        (LOCAL_ROOT / "bin").mkdir(parents=True, exist_ok=True)
        shutil.copyfile(FINGERPRINT, LOCAL_ROOT / "bin" / "fingerprint.py")
    else:
        r = subprocess.run([tool("ssh"), "-o", "BatchMode=yes", m.host, "if not exist siitec\\bin mkdir siitec\\bin"],
                           capture_output=True, stdin=subprocess.DEVNULL, creationflags=NO_WINDOW)
        if r.returncode != 0:
            err = r.stderr.decode("utf-8", "replace")
            raise BridgeError(ssh_problem(err) or f"ssh ล้มเหลว: {err.strip()[-300:]}")
        scp_to(m, [AGENT, FINGERPRINT], "bin/")
    _ready.add(m)


def agent(m, action, on_line=print, id="", env="", cmd="", arg="", text=""):
    ensure_agent(m)
    args = ["-Action", action]
    for flag, v in (("-Id", id), ("-EnvId", env), ("-Arg", arg)):
        if v:
            args += [flag, v]
    # free text goes base64: over SSH the remote login shell is cmd.exe, which splits arguments on spaces
    if cmd:
        args += ["-Cmd64", base64.b64encode(cmd.encode("utf-8")).decode()]
    if text:
        args += ["-Text64", base64.b64encode(text.encode("utf-8")).decode()]
    if m.local:
        full = ["powershell", "-NoProfile", "-ExecutionPolicy", "Bypass", "-File", str(AGENT), "-Root", str(LOCAL_ROOT)] + args
    else:
        full = [tool("ssh"), "-o", "BatchMode=yes", m.host, "powershell", "-NoProfile", "-ExecutionPolicy", "Bypass",
                "-File", "siitec/bin/agent.ps1"] + args
    res = AgentResult(0)
    tail = []

    def line(l):
        if l.startswith("@@JSON "):
            res.data = json.loads(l[7:])
        elif l.startswith("@@ERROR "):
            res.error = l[8:]
        elif l.startswith("@@"):
            res.flags.append(l[2:])
        else:
            tail.append(l)
            del tail[:-20]
            on_line(l)
    res.code = _stream(full, line)
    if res.code == 255 and not m.local and not res.error:
        res.error = ssh_problem("\n".join(tail)) or "การเชื่อมต่อ SSH หลุด"
    return res


def scp_to(m, files, rel_dir):
    if m.local:
        d = LOCAL_ROOT / rel_dir
        d.mkdir(parents=True, exist_ok=True)
        for f in files:
            shutil.copyfile(f, d / Path(f).name)
        return
    r = subprocess.run([tool("scp"), "-o", "BatchMode=yes", "-q"] + [str(f) for f in files] + [f"{m.host}:siitec/{rel_dir}"],
                       capture_output=True, stdin=subprocess.DEVNULL, creationflags=NO_WINDOW)
    if r.returncode != 0:
        err = r.stderr.decode("utf-8", "replace")
        raise BridgeError(ssh_problem(err) or f"ส่งไฟล์ไม่สำเร็จ: {err.strip()[-300:]}")


def scp_from(m, rel, dest_dir):
    """copy a remote file or folder into dest_dir; False if it does not exist"""
    dest_dir = Path(dest_dir)
    dest_dir.mkdir(parents=True, exist_ok=True)
    if m.local:
        src = LOCAL_ROOT / rel
        if src.is_dir():
            shutil.copytree(src, dest_dir / src.name, dirs_exist_ok=True)
        elif src.exists():
            shutil.copyfile(src, dest_dir / src.name)
        else:
            return False
        return True
    r = subprocess.run([tool("scp"), "-o", "BatchMode=yes", "-q", "-r", f"{m.host}:siitec/{rel}", str(dest_dir)],
                       capture_output=True, stdin=subprocess.DEVNULL, creationflags=NO_WINDOW)
    return r.returncode == 0


def open_shell(m):
    if m.local:
        subprocess.Popen(["powershell", "-NoLogo", "-NoExit", "-Command", f"Set-Location '{LOCAL_ROOT}'"],
                         creationflags=getattr(subprocess, "CREATE_NEW_CONSOLE", 0))
    else:
        subprocess.Popen([tool("ssh"), "-t", m.host, "powershell", "-NoLogo"], creationflags=getattr(subprocess, "CREATE_NEW_CONSOLE", 0))


# ---------------------------------------------------------------- env lock (our venv is the template)

@dataclass
class Lock:
    python: str
    packages: list
    torch: list
    backend: str
    skipped: list
    hash: str
    venv: str


def export_lock(venv):
    py = Path(venv) / "Scripts" / "python.exe"
    if not py.exists():
        raise BridgeError(f"ไม่พบ venv ที่ {venv} (ต้องมี Scripts\\python.exe)")
    run = lambda *a: subprocess.run([str(py), *a], capture_output=True, text=True, creationflags=NO_WINDOW)
    ver = run("-c", "import sys; print('%d.%d.%d' % sys.version_info[:3])").stdout.strip()
    r = run("-m", "pip", "freeze", "--exclude-editable")
    if r.returncode != 0:
        uv = shutil.which("uv")
        if not uv:
            raise BridgeError("venv นี้ไม่มี pip และไม่มี uv บนเครื่องเรา")
        r = subprocess.run([uv, "pip", "freeze", "--python", str(py)], capture_output=True, text=True, creationflags=NO_WINDOW)
    packages, torch, skipped, backend = [], [], [], "cpu"
    for line in r.stdout.splitlines():
        line = line.strip()
        if not line or line.startswith("#"):
            continue
        if line.startswith("-e") or " @ " in line:
            skipped.append(line)
            continue
        name = re.split(r"[=<>!~ \[]", line, maxsplit=1)[0].lower()
        if name == "pip":
            continue
        if name in TORCH_PKGS:
            version, _, local = line.split("==", 1)[1].partition("+")
            torch.append(f"{name}=={version}")
            if local.startswith("cu"):
                backend = local
        else:
            packages.append(line)
    digest = hashlib.sha1("\n".join([ver, backend] + sorted(packages) + sorted(torch)).encode()).hexdigest()[:12]
    return Lock(ver, packages, torch, backend if torch else "", skipped, digest, str(venv))


def env_sync(m, lock, on_line=print, rebuild=False):
    if rebuild:
        agent(m, "env-remove", on_line, id=lock.hash)
    with tempfile.TemporaryDirectory() as tmp:
        files = [Path(tmp) / f"{lock.hash}.txt"]
        files[0].write_text("\n".join(lock.packages) + "\n", encoding="utf-8")
        if lock.torch:
            files.append(Path(tmp) / f"{lock.hash}.torch.txt")
            files[1].write_text(f"#backend={lock.backend}\n" + "\n".join(lock.torch) + "\n", encoding="utf-8")
        scp_to(m, files, "locks/")
    for s in lock.skipped:
        on_line(f"ข้าม (ติดตั้งจากไฟล์หรือ git ก๊อปไปไม่ได้): {s}")
    r = agent(m, "env-sync", on_line, id=lock.hash, arg=lock.python)
    if r.code != 0:
        raise BridgeError(r.error or f"ซิงก์ env ไม่สำเร็จ (code {r.code})")


# ---------------------------------------------------------------- issues: every error or warning becomes one, with a fix

@dataclass
class Issue:
    machine: str
    level: str          # error | warn
    title: str
    fix: str = None     # key of FIXES
    detail: str = ""
    count: int = 1

    @property
    def key(self):
        return (self.machine, self.title)


# first match wins: specific causes before the generic exception / warning lines
RULES = [
    (r"CUDA out of memory|OutOfMemoryError", "error", "หน่วยความจำ GPU ไม่พอ (CUDA out of memory)", "vram"),
    (r"No module named '([^']+)'", "error", "env ไม่มีแพ็กเกจ {0}", "env-sync"),
    (r"DLL load failed|WinError 126|The specified module could not be found", "error", "โหลด DLL ไม่ได้ (มักขาด Visual C++ Runtime)", "admin:vcredist"),
    (r"driver version is insufficient|NVIDIA driver on your system is too old|found no NVIDIA driver", "error", "ไดรเวอร์ NVIDIA ไม่เข้ากับ torch ชุดนี้", "env-sync"),
    (r"no kernel image is available|not compatible with the current PyTorch installation", "error", "torch ชุดนี้ไม่รองรับการ์ดรุ่นนี้", "env-sync"),
    (r"No space left on device|Errno 28|not enough space on the disk", "error", "ดิสก์เต็ม", "clean"),
    (r"Filename too long|WinError 206|path too long", "error", "path ยาวเกินที่ Windows รับ", "admin:longpaths"),
    (r"is not recognized as an internal or external command", "error", "ไม่พบคำสั่ง: {line}", "env-sync"),
    (r"Max retries exceeded|getaddrinfo failed|ConnectTimeout|Connection reset", "warn", "เครื่องนี้ต่อเน็ตไม่ได้หรือหลุด", None),
    (r"PermissionError|Access is denied", "error", "ไม่มีสิทธิ์เข้าไฟล์หรือโฟลเดอร์ (user siitec ไม่ใช่ admin)", None),
    (r"^(?:[\w.]+\.)?(\w*(?:Error|Exception)): ?(.*)$", "error", "{0}: {1}", None),
    (r"\b(\w*Warning): (.*)$", "warn", "{0}: {1}", None),
]
RULES = [(re.compile(p), lvl, title, fix) for p, lvl, title, fix in RULES]


def classify(line):
    s = line.strip()
    for rx, lvl, title, fix in RULES:
        mt = rx.search(s)
        if mt:
            return lvl, title.format(*[(g or "")[:120] for g in mt.groups()], line=s[:120]), fix
    return None


class IssueWatcher:
    def __init__(self, machine, on_issue=lambda i: None):
        self.machine, self.on_issue, self.issues = machine, on_issue, {}

    def add(self, level, title, fix=None, detail=""):
        key = (self.machine, title)
        if key in self.issues:
            self.issues[key].count += 1
        else:
            self.issues[key] = Issue(self.machine, level, title, fix, detail)
        self.on_issue(self.issues[key])

    def feed(self, line):
        r = classify(line)
        if r:
            self.add(*r, detail=line.strip()[:300])

    def finish(self, code):
        if code not in (0, None) and not any(i.level == "error" for i in self.issues.values()):
            self.add("error", f"งานจบด้วย exit code {code}", None)


def doctor(m, lock=None, on_line=print):
    """(info, issues) for a machine: GPU, VRAM, disk, network, env, the friend window"""
    r = agent(m, "doctor", on_line)
    if r.code != 0 or not r.data:
        return None, [Issue(m.name, "error", r.error or "ตรวจเครื่องไม่ได้", None)]
    d, out = r.data, []
    add = lambda lvl, title, fix=None: out.append(Issue(m.name, lvl, title, fix))
    if not d["gpus"]:
        add("error", "ไม่พบการ์ด NVIDIA หรือยังไม่ได้ลงไดรเวอร์", "admin:driver")
    for g in d["gpus"]:
        free = g["mem_total"] - g["mem_used"]
        if g["mem_used"] > 1024 and not any(j.get("alive") for j in d["jobs"]):
            names = ", ".join(sorted({p["name"] for p in d["gpu_procs"]})) or "โปรแกรมอื่น"
            add("warn", f"VRAM ถูกใช้อยู่ {g['mem_used']} MB (เหลือ {free} MB) โดย {names}", "vram")
        if g["temp"] >= 85:
            add("warn", f"GPU ร้อน {g['temp']}°C", None)
    if d["gpus"] and (d.get("cuda_init") != 0 or not d.get("cuda_devices")):
        add("error", f"user นี้ใช้ CUDA ไม่ได้ (cuInit = {d.get('cuda_init')}): งาน GPU จะรันบน CPU แทน", None)
    if d["disk_free_gb"] < 5:
        add("error", f"ดิสก์เหลือ {d['disk_free_gb']} GB", "clean")
    elif d["disk_free_gb"] < 15:
        add("warn", f"ดิสก์เหลือ {d['disk_free_gb']} GB (env ที่มี torch ใช้ราว 6 GB)", "clean")
    if d["ram_free_gb"] < 1:
        add("warn", f"RAM ว่างเหลือ {d['ram_free_gb']} GB จาก {d['ram_total_gb']} GB", None)
    if not (d["net"]["pypi"] and d["net"]["wheels"]):
        add("warn", "เข้า PyPI ไม่ได้: ซิงก์ env ผ่านเน็ตเครื่องนี้ไม่ได้", None)
    if not d["net"]["hf"]:
        add("warn", "เข้า Hugging Face ไม่ได้: โหลดน้ำหนักโมเดลไม่ได้", None)
    if lock:
        env = next((e for e in d["envs"] if e["hash"] == lock.hash), None)
        if not env or not env["ready"]:
            add("warn", "env ยังไม่ตรงกับ venv ของเรา", "env-sync")
        elif lock.backend.startswith("cu") and not env["cuda"]:
            add("error", "torch ใน env มองไม่เห็น GPU", "env-sync")
    for j in d["jobs"]:
        if j["state"] == "running" and not j["alive"]:
            add("warn", f"งาน {j['id']} หยุดกลางทาง (การเชื่อมต่อหลุดหรือเครื่องรีสตาร์ต)", None)
    if not m.local and not d["admin_channel"]:
        add("warn", "หน้าต่างฝั่งเพื่อนเป็นเวอร์ชันเก่า ส่งคำขอ admin ไม่ได้: ให้เพื่อนโหลด .bat ใหม่แล้วกดติดตั้งอีกครั้ง", None)
    if not d["tar"]:
        add("error", "เครื่องนี้ไม่มี tar (Windows เก่ากว่า 10 รุ่น 1803)", None)
    return d, out


# ---------------------------------------------------------------- jobs

@dataclass
class JobResult:
    id: str
    code: int
    local_dir: Path
    issues: list


def pack(folder, dest):
    folder = Path(folder).resolve()

    def keep(ti):
        return None if set(Path(ti.name).parts) & SKIP_DIRS else ti
    with tarfile.open(dest, "w:gz") as tf:
        for p in sorted(folder.iterdir()):
            tf.add(p, arcname=p.name, filter=keep)
    return Path(dest).stat().st_size


def run_job(m, folder, command, pull="out", lock=None, on_line=print, on_issue=lambda i: None, index=0, count=1, runs=None):
    folder = Path(folder)
    if not folder.is_dir():
        raise BridgeError(f"ไม่มีโฟลเดอร์ {folder}")
    if pull and (Path(pull).is_absolute() or ".." in Path(pull).parts):
        raise BridgeError("โฟลเดอร์ผลต้องเป็น path ภายในโฟลเดอร์งาน เช่น out")
    cmd = command.replace("{i}", str(index)).replace("{n}", str(count))
    jid = datetime.datetime.now().strftime("%m%d-%H%M%S-") + uuid.uuid4().hex[:4]
    agent(m, "prep", on_line, id=jid)
    with tempfile.TemporaryDirectory() as tmp:
        bundle = Path(tmp) / "bundle.tgz"
        size = pack(folder, bundle)
        on_line(f"ส่งโฟลเดอร์ {folder.name} ({size / 1e6:.1f} MB) ไปเครื่อง {m.name}")
        scp_to(m, [bundle], f"jobs/{jid}/")
    watch = IssueWatcher(m.name, on_issue)

    def line(l):
        on_line(l)
        watch.feed(l)
    on_line(f"$ {cmd}")
    r = agent(m, "job", line, id=jid, env=lock.hash if lock else "", cmd=cmd)
    if any(f.startswith("ENV-MISSING") for f in r.flags):
        watch.add("error", "env ยังไม่ได้สร้างบนเครื่องนี้", "env-sync")
    if r.error:
        watch.add("error", r.error, None)
    missing = next((f[9:] for f in r.flags if f.startswith("NOTFOUND ")), None)
    if missing:   # checked by the agent before starting, whatever language Windows prints errors in
        watch.add("error", f"ไม่พบโปรแกรม '{missing}' บนเครื่องนี้: ตรวจชื่อคำสั่ง หรือซิงก์ env", "env-sync")
    if "KILLED" in r.flags:
        watch.add("warn", "งานถูกหยุดกลางทาง", None)
    else:
        watch.finish(r.code)
    local_dir = Path(runs or load_settings()["runs"]) / m.name / jid
    scp_from(m, f"jobs/{jid}/log.txt", local_dir)
    if pull:
        if scp_from(m, f"jobs/{jid}/work/{Path(pull).as_posix()}", local_dir):
            on_line(f"ดึงผลกลับมาที่ {local_dir}")
        else:
            watch.add("warn", f"งานไม่ได้สร้างโฟลเดอร์ผล '{pull}'", None)
    return JobResult(jid, r.code, local_dir, list(watch.issues.values()))


# ---------------------------------------------------------------- fixes

ADMIN_FIXES = {"vcredist": "ลง Visual C++ Runtime ของ Microsoft", "longpaths": "เปิดให้ Windows รับ path ยาว",
               "driver": "เปิดหน้าดาวน์โหลดไดรเวอร์ NVIDIA ให้เพื่อนอัปเดต", "message": "แสดงข้อความถึงเพื่อน"}


def request_admin(m, fix, text="", on_line=print, wait=900):
    """ask the friend's window to run one whitelisted admin fix; returns the friend's answer"""
    if m.local:
        raise BridgeError("เครื่องนี้คือเครื่องเรา: งานที่ต้องใช้ admin ให้ทำเองบนเครื่องนี้")
    rid = uuid.uuid4().hex[:10]
    r = agent(m, "request", on_line, id=rid, arg=fix, text=text)
    if r.code != 0:
        raise BridgeError(r.error or "ส่งคำขอไม่สำเร็จ")
    on_line(f"ส่งคำขอ '{ADMIN_FIXES.get(fix, fix)}' แล้ว รอเพื่อนกดอนุมัติบนหน้าต่างของเขา...")
    end = time.time() + wait
    while time.time() < end:
        time.sleep(5)
        r = agent(m, "request-result", lambda l: None, id=rid)
        if r.data and r.data.get("state") != "waiting":
            on_line(f"เพื่อนตอบ: {r.data.get('state')}")
            for l in (r.data.get("output") or "").splitlines()[-15:]:
                on_line("  " + l)
            return r.data
    raise BridgeError("เพื่อนยังไม่ตอบคำขอภายใน 15 นาที")


def _vram(m, lock, on_line):
    d, _ = doctor(m, None, on_line)
    names = ", ".join(sorted({p["name"] for p in (d or {}).get("gpu_procs", [])})) or "เกมหรือโปรแกรมที่ใช้การ์ดจอ"
    return request_admin(m, "message", f"ทีมต้องการใช้ GPU ช่วยปิด {names} ชั่วคราวได้ไหม", on_line)


FIXES = {
    "env-sync": ("ซิงก์ env ให้ตรงกับ venv ของเรา", lambda m, lock, out: env_sync(m, lock, out)),
    "env-rebuild": ("ลบ env แล้วสร้างใหม่ทั้งชุด", lambda m, lock, out: env_sync(m, lock, out, rebuild=True)),
    "clean": ("ล้างงานเก่ากับ cache ของ uv", lambda m, lock, out: agent(m, "clean", out)),
    "kill": ("หยุดงานของทีมที่ค้างอยู่", lambda m, lock, out: agent(m, "kill", out)),
    "vram": ("ขอให้เพื่อนปิดโปรแกรมที่ใช้ GPU", _vram),
    "admin:vcredist": ("ขอเพื่อน: " + ADMIN_FIXES["vcredist"], lambda m, lock, out: request_admin(m, "vcredist", "", out)),
    "admin:longpaths": ("ขอเพื่อน: " + ADMIN_FIXES["longpaths"], lambda m, lock, out: request_admin(m, "longpaths", "", out)),
    "admin:driver": ("ขอเพื่อน: " + ADMIN_FIXES["driver"], lambda m, lock, out: request_admin(m, "driver", "", out)),
}


def apply_fix(fix, m, lock, on_line=print):
    if fix not in FIXES:
        raise BridgeError(f"ไม่รู้จักวิธีแก้ {fix}")
    if fix.startswith("env") and not lock:
        raise BridgeError("ต้องเลือก venv ของเราก่อน")
    return FIXES[fix][1](m, lock, on_line)


# ---------------------------------------------------------------- fingerprint: same inputs, compared with our machine

def fingerprint_local(venv):
    r = subprocess.run([str(Path(venv) / "Scripts" / "python.exe"), str(FINGERPRINT)], capture_output=True, text=True, creationflags=NO_WINDOW)
    line = next((l for l in r.stdout.splitlines() if l.startswith("@@JSON ")), None)
    return json.loads(line[7:]) if line else {}


def fingerprint(m, lock, on_line=print):
    return agent(m, "fingerprint", on_line, env=lock.hash).data or {}


def compare(ref, other):
    """largest absolute difference per computation; None where either side could not run it"""
    out = {}
    for k in ("np64", "cpu32", "gpu32", "gpu16"):
        a, b = ref.get(k), other.get(k)
        out[k] = max(abs(x - y) for x, y in zip(a, b)) if a and b and len(a) == len(b) else None
    return out


# ---------------------------------------------------------------- group chat + file sharing (HTTP + SSH friend sync)

def _as_list(x):
    if x is None:
        return []
    return x if isinstance(x, list) else [x]


def chat_store(s=None):
    cs = (s or load_settings())["chat"]
    return chat.ChatStore(cs["dir"])


def chat_backend(s=None):
    """Return a ChatClient (when connected to remote host or local live server) or ChatStore (offline host mode)."""
    cs = (s or load_settings())["chat"]
    if cs.get("mode") == "client":
        return chat.ChatClient(cs["server"], room_key=cs.get("key", ""))
    port = int(cs.get("port") or chat.DEFAULT_PORT)
    client = chat.ChatClient(f"127.0.0.1:{port}", room_key=cs.get("key", ""), timeout=1.5)
    try:
        client.ping()
        return client
    except chat.ChatError:
        return chat.ChatStore(cs["dir"])


def chat_channels(s=None):
    try:
        return chat_backend(s).state(after=10**9)["channels"]
    except chat.ChatError as e:
        raise BridgeError(str(e))


def chat_create_channel(name, s=None):
    try:
        return chat_backend(s).create_channel(name)
    except chat.ChatError as e:
        raise BridgeError(str(e))


def chat_messages(channel=None, limit=50, after=0, s=None):
    try:
        return chat_backend(s).state(after=after, channel=channel, limit=limit)["messages"]
    except chat.ChatError as e:
        raise BridgeError(str(e))


def chat_send(channel="general", text="", files=None, sender=None, role="team", s=None):
    s = s or load_settings()
    who = sender or s["chat"].get("name") or "team"
    try:
        return chat_backend(s).send_message(channel=channel, sender=who, text=text, files=files or [], role=role)
    except chat.ChatError as e:
        raise BridgeError(str(e))


def chat_pull_file(file_id, dest_dir=".", s=None):
    try:
        return chat_backend(s).download_file(file_id, dest_dir)
    except chat.ChatError as e:
        raise BridgeError(str(e))


def chat_sync_machine(m, store=None, s=None, on_line=lambda l: None):
    """Two-way chat & attachment sync with a friend machine over SSH (for one-way Tailscale shares)."""
    s = s or load_settings()
    store = store or chat_store(s)
    cursors = s["chat"].setdefault("cursors", {})
    after_id = cursors.get(m.name, "")
    r = agent(m, "chat-poll", lambda l: None, arg=after_id)
    if r.code != 0 or not r.data:
        raise BridgeError(r.error or f"ซิงก์แชตกับ {m.name} ไม่ได้")
    d = r.data
    if not d.get("enabled"):
        return {"machine": m.name, "enabled": False, "pulled": 0, "pushed": 0}

    pulled = 0
    new_cursor = after_id
    outbox_msgs = _as_list(d.get("outbox_msgs"))
    if outbox_msgs:
        with tempfile.TemporaryDirectory() as tmp:
            for msg in outbox_msgs:
                if not isinstance(msg, dict) or not msg.get("id"):
                    continue
                mid = str(msg["id"])
                attached = []
                for att in _as_list(msg.get("files")):
                    if not isinstance(att, dict) or not att.get("id"):
                        continue
                    fid = str(att["id"])
                    existing_p, existing_info = store.file_path(fid)
                    if existing_p:
                        attached.append(existing_info)
                        continue
                    dl_root = Path(tmp) / fid
                    if scp_from(m, f"chat/stage_out/{fid}", dl_root):
                        inner = dl_root / fid
                        search_dir = inner if inner.is_dir() else dl_root
                        found = [p for p in search_dir.iterdir() if p.is_file()]
                        if found:
                            attached.append(store.upload_file(found[0], file_id=fid))
                            continue
                    attached.append({
                        "id": fid,
                        "name": chat.clean_filename(att.get("name", "file")),
                        "size": int(att.get("size", 0)),
                        "sha256": str(att.get("sha256", "")),
                        "mime": str(att.get("mime", "application/octet-stream")),
                    })
                try:
                    store.send_message(
                        channel=msg.get("channel") or "general",
                        sender=msg.get("sender") or m.name,
                        text=msg.get("text") or "",
                        files=attached,
                        role=msg.get("role") or "friend",
                        msg_id=mid,
                        ts=msg.get("ts"),
                    )
                    pulled += 1
                except chat.ChatError:
                    pass
                if mid > new_cursor:
                    new_cursor = mid
        if new_cursor != after_id:
            cursors[m.name] = new_cursor
            save_settings(s)

    inbox_seq = int(d.get("inbox_seq") or 0)
    remote_chans = [str(c) for c in _as_list(d.get("channels")) if c]
    have_files = set(str(f) for f in _as_list(d.get("have_files")) if f)
    wants = [str(f) for f in _as_list(d.get("wants")) if f]
    st = store.state(after=inbox_seq)
    new_msgs = st["messages"]
    chans_changed = st["channels"] != remote_chans
    files_to_push = {}
    for msg in new_msgs:
        for att in msg.get("files") or []:
            fid = att.get("id")
            if fid and fid not in have_files and int(att.get("size", 0)) <= chat.AUTO_SYNC_MAX_BYTES:
                p, info = store.file_path(fid)
                if p:
                    files_to_push[fid] = (p, info)
    for fid in wants:
        if fid not in have_files:
            p, info = store.file_path(fid)
            if p:
                files_to_push[fid] = (p, info)

    pushed = 0
    if new_msgs or chans_changed or files_to_push:
        with tempfile.TemporaryDirectory() as tmp:
            stage = Path(tmp) / "pkg"
            stage.mkdir()
            (stage / "channels.json").write_text(json.dumps(st["channels"], ensure_ascii=False, indent=1), encoding="utf-8")
            (stage / "seq.txt").write_text(str(st["seq"]), encoding="utf-8")
            if new_msgs:
                lines = "\n".join(json.dumps({k: v for k, v in msg.items() if k != "seq"}, ensure_ascii=False) for msg in new_msgs) + "\n"
                (stage / "new_messages.jsonl").write_text(lines, encoding="utf-8")
            for fid, (src_p, info) in files_to_push.items():
                fd = stage / "files" / fid
                fd.mkdir(parents=True, exist_ok=True)
                shutil.copy2(src_p, fd / chat.clean_filename(info.get("name") or src_p.name))
            bundle = Path(tmp) / "push.tgz"
            with tarfile.open(bundle, "w:gz") as tf:
                for p in sorted(stage.iterdir()):
                    tf.add(p, arcname=p.name)
            scp_to(m, [bundle], "chat/stage_in/")
        ar = agent(m, "chat-apply", lambda l: None)
        if ar.code != 0:
            raise BridgeError(ar.error or f"อัปเดตแชตฝั่ง {m.name} ไม่สำเร็จ")
        pushed = len(new_msgs)

    if pulled or pushed:
        on_line(f"ซิงก์แชต {m.name}: รับ {pulled} ข้อความ · ส่ง {pushed} ข้อความ")
    return {"machine": m.name, "enabled": True, "pulled": pulled, "pushed": pushed}


def _cli_chat(args, s):
    sub = args[0] if args else "read"
    rest = args[1:]
    if sub == "channels":
        for c in chat_channels(s):
            print(f"#{c}")
    elif sub == "create" and rest:
        chans = chat_create_channel(rest[0], s)
        print(" ".join(f"#{c}" for c in chans))
    elif sub == "read":
        limit, as_json, pos = 30, False, []
        i = 0
        while i < len(rest):
            if rest[i] == "--limit" and i + 1 < len(rest):
                limit = int(rest[i + 1]); i += 2
            elif rest[i] == "--json":
                as_json = True; i += 1
            else:
                pos.append(rest[i]); i += 1
        ch = pos[0] if pos else None
        msgs = chat_messages(channel=ch, limit=limit, s=s)
        if as_json:
            print(json.dumps(msgs, ensure_ascii=False, indent=1))
            return
        for m in msgs:
            ts_short = (m.get("ts") or "")[11:16] or m.get("ts", "")
            badge = f"[{m.get('role', 'team').upper()}]"
            head = f"#{m.get('channel', 'general')} {ts_short} {badge} {m.get('sender', '?')}:"
            if m.get("text"):
                print(f"{head} {m['text']}")
            else:
                print(head)
            for f in m.get("files") or []:
                print(f"   📎 {f.get('name')} ({chat.format_size(f.get('size', 0))}) -> file_id: {f.get('id')}")
    elif sub == "send":
        files, sender, role, pos = [], None, "ai", []
        i = 0
        while i < len(rest):
            if rest[i] == "--file" and i + 1 < len(rest):
                files.append(rest[i + 1]); i += 2
            elif rest[i] == "--name" and i + 1 < len(rest):
                sender = rest[i + 1]; i += 2
            elif rest[i] == "--role" and i + 1 < len(rest):
                role = rest[i + 1]; i += 2
            else:
                pos.append(rest[i]); i += 1
        if len(pos) >= 2:
            channel, text = pos[0], " ".join(pos[1:])
        elif len(pos) == 1:
            if files and pos[0].lstrip("#") in chat_channels(s):
                channel, text = pos[0], ""
            else:
                channel, text = "general", pos[0]
        elif files:
            channel, text = "files", ""
        else:
            raise BridgeError('ต้องระบุข้อความหรือ --file เช่น: python -X utf8 bridge.py chat send general "สวัสดี" --file out/plot.png')
        msg = chat_send(channel=channel, text=text, files=files, sender=sender, role=role, s=s)
        print(json.dumps(msg, ensure_ascii=False))
    elif sub == "pull" and rest:
        fid = rest[0]
        dest = rest[1] if len(rest) > 1 else "."
        out = chat_pull_file(fid, dest, s=s)
        print(str(out))
    elif sub == "sync":
        targets = [find_machine(rest[0], s)] if rest else [m for m in machines(s) if not m.local]
        store = chat_store(s)
        for m in targets:
            res = chat_sync_machine(m, store=store, s=s, on_line=print)
            print(json.dumps(res, ensure_ascii=False))
    elif sub == "config":
        cs = s["chat"]
        i = 0
        while i < len(rest):
            k = rest[i]
            if k in ("--mode", "--server", "--name", "--key", "--dir") and i + 1 < len(rest):
                cs[k[2:]] = rest[i + 1]; i += 2
            elif k == "--port" and i + 1 < len(rest):
                cs["port"] = int(rest[i + 1]); i += 2
            else:
                i += 1
        save_settings(s)
        print(json.dumps(cs, ensure_ascii=False, indent=1))
    elif sub == "serve":
        port = int(s["chat"].get("port") or chat.DEFAULT_PORT)
        if "--port" in rest:
            idx = rest.index("--port")
            if idx + 1 < len(rest):
                port = int(rest[idx + 1])
        store = chat_store(s)
        srv = chat.ChatServer(store, port=port, room_key=s["chat"].get("key", ""))
        srv.start()
        ips = chat.detect_ips()
        addrs = [f"{ip}:{srv.port}" for ip in ips["tailscale"] + ips["lan"]] or [f"127.0.0.1:{srv.port}"]
        print("เปิด Chat Server แล้วที่: " + ", ".join(addrs), flush=True)
        try:
            while True:
                time.sleep(1)
        except KeyboardInterrupt:
            srv.stop()
    else:
        raise BridgeError("คำสั่ง chat: channels | create CH | read [CH] [--limit N] [--json] | send [CH] TEXT [--file PATH] | pull FILE_ID [DIR] | sync [MACHINE] | config | serve")


# ---------------------------------------------------------------- CLI

def main(argv):
    s = load_settings()
    cmd, rest = (argv[0], argv[1:]) if argv else ("", [])
    pull = "out"
    if "--pull" in rest:
        i = rest.index("--pull")
        pull, rest = rest[i + 1], rest[:i] + rest[i + 2:]
    flags = {a for a in rest if a.startswith("--")}
    pos = [a for a in rest if not a.startswith("--")]
    try:
        if cmd == "machines":
            for m in machines(s):
                print(f"{m.name:12} {m.ip}")
        elif cmd == "add" and len(pos) == 2:
            check_name(pos[0])
            set_machines(s, [m for m in machines(s) if m.name != pos[0]] + [Machine(pos[0], pos[1])])
        elif cmd == "remove" and pos:
            set_machines(s, [m for m in machines(s) if m.name != pos[0]])
        elif cmd == "doctor" and pos:
            info, issues = doctor(find_machine(pos[0], s), export_lock(s["venv"]))
            print(json.dumps(info, ensure_ascii=False, indent=1))
            for i in issues:
                print(f"[{i.level}] {i.title}" + (f"   -> fix: {i.fix}" if i.fix else ""))
        elif cmd == "env" and pos:
            env_sync(find_machine(pos[0], s), export_lock(s["venv"]), rebuild="--rebuild" in flags)
        elif cmd == "job" and len(pos) == 3:
            res = run_job(find_machine(pos[0], s), pos[1], pos[2], pull, export_lock(s["venv"]))
            for i in res.issues:
                print(f"[{i.level}] x{i.count} {i.title}" + (f"   -> fix: {i.fix}" if i.fix else ""))
            sys.exit(res.code)
        elif cmd == "fix" and len(pos) == 2:
            apply_fix(pos[1], find_machine(pos[0], s), export_lock(s["venv"]))
        elif cmd == "chat":
            _cli_chat(argv[1:], s)
        else:
            print(__doc__ + ", ".join(FIXES))
    except BridgeError as e:
        sys.exit(f"ผิดพลาด: {e}")


if __name__ == "__main__":
    main(sys.argv[1:])
