"""SIITec GPU Bridge, our side, as a window. Every button runs a bridge.py command and streams its output into the log.
python bridge_gui.py                       open the window
python bridge_gui.py --install-shortcuts   Desktop + Start Menu shortcuts that open it without a console"""
import json, os, queue, shutil, subprocess, sys, threading
import tkinter as tk
from pathlib import Path
from tkinter import filedialog, messagebox, ttk

HERE = Path(__file__).resolve().parent
SETTINGS = Path.home() / ".siitec_bridge.json"
SSH_CONFIG = Path.home() / ".ssh" / "config"
SSH = Path(os.environ.get("WINDIR", "C:/Windows")) / "System32" / "OpenSSH" / "ssh.exe"
NO_WINDOW = getattr(subprocess, "CREATE_NO_WINDOW", 0)
DEFAULTS = {"ip": "", "folder": "", "work": os.environ.get("SIITEC_WORK", "C:/Users/zcban/siitec-work"),
            "org": os.environ.get("SIITEC_ORG", "C:/Users/zcban/siitec-org"),
            "sets": ["train", "rot", "var"], "modes": ["fp32", "fp16"]}


def load_settings():
    s = dict(DEFAULTS)
    if SETTINGS.exists():
        s.update(json.loads(SETTINGS.read_text(encoding="utf-8")))
    if not s["ip"] and SSH_CONFIG.exists():
        text = SSH_CONFIG.read_text(encoding="utf-8")
        block = text.partition("# siitec-bridge begin")[2].partition("# siitec-bridge end")[0]
        s["ip"] = next((l.split()[1] for l in block.splitlines() if l.strip().startswith("HostName") and len(l.split()) > 1), "")
    return s


def pythonw():
    exe = Path(sys.executable)
    w = exe.with_name("pythonw.exe")
    return str(w if w.exists() else exe)


def console_python():
    # the shortcut starts pythonw (Store Python runs it as pythonw3.13.exe); bridge.py runs under the console python
    exe = Path(sys.executable)
    for name in ("python.exe", exe.name.replace("pythonw", "python")):
        if exe.with_name(name).exists():
            return str(exe.with_name(name))
    return shutil.which("python") or str(exe)


def install_shortcuts():
    # Windows resolves the folders (the Desktop is often redirected into OneDrive under a localized name), and
    # WScript.Shell silently fails to save into a non-ASCII path, so each link is saved under %TEMP% and moved
    script = ("foreach ($f in 'Desktop', 'Programs') { "
              "$l = Join-Path ([Environment]::GetFolderPath($f)) 'SIITec GPU Bridge.lnk'; "
              "$tmp = Join-Path $env:TEMP 'siitec-bridge.lnk'; "
              "$s = (New-Object -ComObject WScript.Shell).CreateShortcut($tmp); "
              f"$s.TargetPath = '{pythonw()}'; $s.Arguments = '\"{HERE / 'bridge_gui.py'}\"'; $s.WorkingDirectory = '{HERE}'; "
              r"$s.IconLocation = (Join-Path $env:windir 'System32\shell32.dll') + ',12'; $s.Save(); "
              "Move-Item -LiteralPath $tmp -Destination $l -Force; $l }")
    r = subprocess.run(["powershell", "-NoProfile", "-Command", "[Console]::OutputEncoding = [Text.Encoding]::UTF8; " + script],
                       capture_output=True, check=True, creationflags=NO_WINDOW)
    return r.stdout.decode("utf-8").splitlines()


class App:
    def __init__(self, root):
        self.root, self.s, self.proc, self.q = root, load_settings(), None, queue.Queue()
        root.title("SIITec GPU Bridge (ฝั่งทีม)")
        root.geometry("860x700")
        root.minsize(720, 560)
        style = ttk.Style()
        style.configure(".", font=("Leelawadee UI", 10))
        style.configure("Big.TLabel", font=("Leelawadee UI", 11, "bold"))
        pad = {"padx": 10, "pady": 6}

        conn = ttk.LabelFrame(root, text="เครื่องเพื่อน")
        conn.pack(fill="x", **pad)
        ttk.Label(conn, text="Tailscale IP").grid(row=0, column=0, sticky="w", padx=8, pady=6)
        self.ip = tk.StringVar(value=self.s["ip"])
        ttk.Entry(conn, textvariable=self.ip, width=20).grid(row=0, column=1, sticky="w")
        self.b_connect = ttk.Button(conn, text="เชื่อมต่อ", command=self.connect)
        self.b_connect.grid(row=0, column=2, padx=6)
        self.b_check = ttk.Button(conn, text="ตรวจสอบ", command=lambda: self.run("check"))
        self.b_check.grid(row=0, column=3)
        ttk.Label(conn, text="สถานะ").grid(row=1, column=0, sticky="w", padx=8, pady=6)
        self.status = ttk.Label(conn, text="ยังไม่ได้ตรวจ", style="Big.TLabel", foreground="gray")
        self.status.grid(row=1, column=1, columnspan=4, sticky="w")
        self.b_install = ttk.Button(conn, text="ติดตั้งบนเครื่องเพื่อน (ครั้งแรก)", command=self.install)
        self.b_install.grid(row=0, column=4, padx=6)
        self.b_shell = ttk.Button(conn, text="เปิด PowerShell เครื่องเพื่อน", command=self.shell)
        self.b_shell.grid(row=0, column=5)

        job = ttk.LabelFrame(root, text="ให้ OWLv2 หากรอบบน GPU เพื่อน")
        job.pack(fill="x", **pad)
        job.columnconfigure(1, weight=1)
        ttk.Label(job, text="โฟลเดอร์ที่มี prompts.txt").grid(row=0, column=0, sticky="w", padx=8, pady=6)
        self.folder = tk.StringVar(value=self.s["folder"])
        ttk.Entry(job, textvariable=self.folder).grid(row=0, column=1, sticky="ew")
        ttk.Button(job, text="เลือก...", command=self.pick_folder).grid(row=0, column=2, padx=6)
        opts = ttk.Frame(job)
        opts.grid(row=1, column=0, columnspan=3, sticky="w", padx=8, pady=(0, 6))
        self.sets = {k: tk.BooleanVar(value=k in self.s["sets"]) for k in ("train", "rot", "var")}
        self.modes = {k: tk.BooleanVar(value=k in self.s["modes"]) for k in ("fp32", "fp16")}
        ttk.Label(opts, text="ชุดภาพ").pack(side="left")
        for k, v in self.sets.items():
            ttk.Checkbutton(opts, text=k, variable=v).pack(side="left", padx=4)
        ttk.Label(opts, text="   ความแม่นยำ").pack(side="left")
        for k, v in self.modes.items():
            ttk.Checkbutton(opts, text=k, variable=v).pack(side="left", padx=4)
        self.b_cands = ttk.Button(job, text="▶  เริ่มหากรอบ", command=self.cands)
        self.b_cands.grid(row=2, column=0, sticky="w", padx=8, pady=(0, 8))
        ttk.Button(job, text="เปิดโฟลเดอร์ผล", command=self.open_results).grid(row=2, column=1, sticky="w", pady=(0, 8))

        paths = ttk.LabelFrame(root, text="โฟลเดอร์บนเครื่องเรา")
        paths.pack(fill="x", **pad)
        paths.columnconfigure(1, weight=1)
        self.work, self.org = tk.StringVar(value=self.s["work"]), tk.StringVar(value=self.s["org"])
        for r, (label, var) in enumerate([("SIITEC_WORK (ภาพ + analysis)", self.work), ("SIITEC_ORG (siitec_owl.py)", self.org)]):
            ttk.Label(paths, text=label).grid(row=r, column=0, sticky="w", padx=8, pady=3)
            ttk.Entry(paths, textvariable=var).grid(row=r, column=1, sticky="ew", pady=3)
            ttk.Button(paths, text="เลือก...", command=lambda v=var: self.pick(v)).grid(row=r, column=2, padx=6)

        logf = ttk.LabelFrame(root, text="บันทึก")
        logf.pack(fill="both", expand=True, **pad)
        bar = ttk.Frame(logf)
        bar.pack(fill="x", padx=6, pady=(4, 0))
        self.running = ttk.Label(bar, text="")
        self.running.pack(side="left")
        self.b_stop = ttk.Button(bar, text="■ หยุดงานนี้", command=self.stop, state="disabled")
        self.b_stop.pack(side="right")
        ttk.Button(bar, text="ล้าง", command=lambda: self.log.delete("1.0", "end")).pack(side="right", padx=6)
        self.log = tk.Text(logf, font=("Consolas", 10), wrap="word", height=12, background="#fbfbfb")
        sb = ttk.Scrollbar(logf, command=self.log.yview)
        self.log.configure(yscrollcommand=sb.set)
        sb.pack(side="right", fill="y", pady=6)
        self.log.pack(fill="both", expand=True, padx=(6, 0), pady=6)
        self.busy_buttons = [self.b_connect, self.b_check, self.b_install, self.b_cands]

        root.protocol("WM_DELETE_WINDOW", self.close)
        root.after(100, self.pump)
        if self.ip.get():
            self.ping()
        else:
            self.write("ใส่ Tailscale IP ที่เพื่อนส่งมา แล้วกด 'เชื่อมต่อ'\n")

    # ---------- helpers ----------
    def save(self):
        self.s.update(ip=self.ip.get().strip(), folder=self.folder.get().strip(), work=self.work.get().strip(),
                      org=self.org.get().strip(), sets=[k for k, v in self.sets.items() if v.get()],
                      modes=[k for k, v in self.modes.items() if v.get()])
        SETTINGS.write_text(json.dumps(self.s, ensure_ascii=False, indent=1), encoding="utf-8")

    def env(self):
        return dict(os.environ, SIITEC_WORK=self.work.get().strip(), SIITEC_ORG=self.org.get().strip(),
                    PYTHONIOENCODING="utf-8", PYTHONUNBUFFERED="1")

    def write(self, text):
        self.log.insert("end", text)
        self.log.see("end")

    def set_status(self, text, color):
        self.status.configure(text=text, foreground=color)

    def pick(self, var):
        d = filedialog.askdirectory(initialdir=var.get() or str(Path.home()))
        if d:
            var.set(d)

    def pick_folder(self):
        self.pick(self.folder)

    # ---------- running bridge.py ----------
    def run(self, *args, after=None):
        if self.proc:
            return
        self.save()
        self.write(f"\n$ bridge {' '.join(args)}\n")
        self.proc = subprocess.Popen([console_python(), "-u", str(HERE / "bridge.py"), *args],
                                     stdout=subprocess.PIPE, stderr=subprocess.STDOUT, stdin=subprocess.DEVNULL,
                                     env=self.env(), creationflags=NO_WINDOW)
        self.after = after
        for b in self.busy_buttons:
            b.configure(state="disabled")
        self.b_stop.configure(state="normal")
        self.running.configure(text=f"กำลังทำ: {args[0]} ...")
        threading.Thread(target=self.read, args=(self.proc,), daemon=True).start()

    def read(self, proc):
        for raw in iter(proc.stdout.readline, b""):
            self.q.put(raw.decode("utf-8", "replace").replace("\r\n", "\n"))
        self.q.put(("done", proc.wait()))

    def pump(self):
        try:
            while True:
                item = self.q.get_nowait()
                if isinstance(item, tuple):
                    self.finished(item[1])
                else:
                    self.write(item)
        except queue.Empty:
            pass
        self.root.after(100, self.pump)

    def finished(self, code):
        self.proc = None
        for b in self.busy_buttons:
            b.configure(state="normal")
        self.b_stop.configure(state="disabled")
        self.running.configure(text="")
        self.write("เสร็จ\n" if code == 0 else f"จบด้วยข้อผิดพลาด (code {code})\n")
        if self.after:
            self.after(code)
        self.ping()

    def stop(self):
        if self.proc:
            self.proc.kill()
            self.write("หยุดฝั่งเราแล้ว ถ้างานบนเครื่องเพื่อนยังค้างอยู่ ให้เพื่อนกด 'หยุดชั่วคราว' หรือรอจนจบ\n")

    def ping(self):
        if not self.ip.get().strip():
            return
        self.set_status("กำลังตรวจ...", "gray")

        def go():
            r = subprocess.run([str(SSH), "-o", "BatchMode=yes", "-o", "ConnectTimeout=8", "siitec-gpu",
                                "nvidia-smi --query-gpu=name,memory.total --format=csv,noheader"],
                               capture_output=True, creationflags=NO_WINDOW)
            out = r.stdout.decode("utf-8", "replace").strip().splitlines()
            if r.returncode == 0 and out:
                msg, color = f"เชื่อมต่อได้ · {out[0].replace(',', ' ·')}", "#1b7f3b"
            else:
                msg, color = "เชื่อมต่อไม่ได้ (เครื่องเพื่อนปิด / Tailscale ไม่ได้เปิด / เพื่อนกดหยุดชั่วคราว)", "#b3261e"
            self.root.after(0, self.set_status, msg, color)
        threading.Thread(target=go, daemon=True).start()

    # ---------- buttons ----------
    def connect(self):
        ip = self.ip.get().strip()
        if not ip.startswith("100.") and ":" not in ip:
            if not messagebox.askyesno("IP แปลก", f"{ip} ไม่ใช่ IP ของ Tailscale (ปกติขึ้นต้นด้วย 100.) ใช้ต่อไหม?"):
                return
        self.run("connect", ip)

    def install(self):
        if messagebox.askyesno("ติดตั้งบนเครื่องเพื่อน",
                               "จะลง Python + torch (ราว 3 GB) บนเครื่องเพื่อน ส่งภาพ 3 ชุด (ราว 67 MB) และโหลด OWLv2\n"
                               "ใช้เวลาราว 10-30 นาทีตามความเร็วเน็ตของเพื่อน เริ่มเลยไหม?"):
            self.run("install")

    def cands(self):
        folder = Path(self.folder.get().strip().strip('"'))
        if not (folder / "prompts.txt").exists():
            messagebox.showerror("ไม่พบ prompts.txt", f"ไม่มี prompts.txt ใน\n{folder}")
            return
        sets = [k for k, v in self.sets.items() if v.get()]
        modes = [k for k, v in self.modes.items() if v.get()]
        if not sets or not modes:
            messagebox.showerror("เลือกไม่ครบ", "เลือกชุดภาพและความแม่นยำอย่างน้อยอย่างละ 1")
            return
        self.run("cands", str(folder), "--sets", ",".join(sets), "--modes", ",".join(modes))

    def shell(self):
        subprocess.Popen([str(SSH), "-t", "siitec-gpu", "powershell", "-NoLogo"],
                         creationflags=getattr(subprocess, "CREATE_NEW_CONSOLE", 0))

    def open_results(self):
        d = Path(self.work.get().strip()) / "analysis" / "remote"
        d.mkdir(parents=True, exist_ok=True)
        os.startfile(d)

    def close(self):
        if self.proc and not messagebox.askyesno("ยังมีงานอยู่", "งานยังไม่เสร็จ ปิดแล้วงานจะหยุด ปิดเลยไหม?"):
            return
        if self.proc:
            self.proc.kill()
        self.save()
        self.root.destroy()


def main():
    if "--install-shortcuts" in sys.argv:
        print(*install_shortcuts(), sep="\n")
        return
    try:
        import ctypes
        ctypes.windll.shcore.SetProcessDpiAwareness(1)
    except Exception:
        pass
    root = tk.Tk()
    try:
        root.iconbitmap(default=str(Path(os.environ.get("WINDIR", "C:/Windows")) / "System32" / "shell32.dll"))
    except tk.TclError:
        pass
    app = App(root)
    png = os.environ.get("BRIDGE_PREVIEW_PNG")
    if png:
        def shot():
            from PIL import ImageGrab
            root.update()
            x, y = root.winfo_rootx(), root.winfo_rooty()
            ImageGrab.grab((x, y, x + root.winfo_width(), y + root.winfo_height())).save(png)
            root.destroy()
        root.attributes("-topmost", True)
        root.after(9000, shot)
    root.mainloop()


if __name__ == "__main__":
    main()
