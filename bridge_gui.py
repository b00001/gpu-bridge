"""SIITec GPU Bridge, our side, as a window over bridge.py: machines, the env template, jobs, and every error or warning
from the machines as an issue with a fix button.
python bridge_gui.py                       open the window
python bridge_gui.py --install-shortcuts   Desktop + Start Menu shortcuts that open it without a console"""
import os, queue, subprocess, sys, threading, time
import tkinter as tk
from pathlib import Path
from tkinter import filedialog, messagebox, simpledialog, ttk

import bridge as b

HERE = Path(__file__).resolve().parent
NO_WINDOW = b.NO_WINDOW
DOCTOR_EVERY = 180   # seconds between automatic health checks of idle machines


def pythonw():
    exe = Path(sys.executable)
    w = exe.with_name("pythonw.exe")
    return str(w if w.exists() else exe)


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
        self.root, self.s, self.q = root, b.load_settings(), queue.Queue()
        self.busy = {}            # machine name -> what it is doing
        self.info = {}            # machine name -> last doctor info
        self.issues = {}          # (machine, title) -> Issue
        self.lock, self.lock_venv = None, None
        self.last_doctor = {}
        root.title("SIITec GPU Bridge (ฝั่งทีม)")
        root.geometry("1060x820")
        root.minsize(900, 680)
        st = ttk.Style()
        st.configure(".", font=("Leelawadee UI", 10))
        st.configure("Treeview", rowheight=24)
        st.configure("Treeview.Heading", font=("Leelawadee UI", 10, "bold"))
        pad = {"padx": 10, "pady": 4}

        # ---- machines
        mf = ttk.LabelFrame(root, text="เครื่อง")
        mf.pack(fill="x", **pad)
        cols = ("ip", "state", "gpu", "vram", "disk", "env")
        self.mtree = ttk.Treeview(mf, columns=cols, height=4, selectmode="extended")
        for c, (t, w) in zip(("#0",) + cols, [("ชื่อ", 110), ("IP", 120), ("สถานะ", 170), ("GPU", 190), ("VRAM ใช้/ทั้งหมด", 120), ("ดิสก์ว่าง", 80), ("env", 150)]):
            self.mtree.heading(c, text=t, anchor="w")
            self.mtree.column(c, width=w, stretch=c in ("state", "gpu", "env"))
        self.mtree.tag_configure("bad", foreground="#b3261e")
        self.mtree.tag_configure("warn", foreground="#9a5b00")
        self.mtree.tag_configure("ok", foreground="#1b6e34")
        self.mtree.pack(fill="x", padx=8, pady=(6, 2))
        mb = ttk.Frame(mf)
        mb.pack(fill="x", padx=8, pady=(0, 6))
        for text, fn in [("เพิ่มเครื่อง", self.add_machine), ("ลบ", self.remove_machine), ("ตรวจอาการ", self.check_selected),
                         ("ซิงก์ env", lambda: self.fix_selected("env-sync")), ("เทียบผลกับเครื่องเรา", self.compare_selected),
                         ("หยุดงานค้าง", lambda: self.fix_selected("kill")), ("ล้างพื้นที่", lambda: self.fix_selected("clean")),
                         ("เปิด PowerShell", self.shell_selected)]:
            ttk.Button(mb, text=text, command=fn).pack(side="left", padx=(0, 6))
        ttk.Label(mb, text="(ไม่เลือก = ทุกเครื่อง)", foreground="gray").pack(side="left")

        # ---- env template
        ef = ttk.LabelFrame(root, text="env ต้นแบบ (venv บนเครื่องเรา ที่จะก๊อปไปทุกเครื่อง)")
        ef.pack(fill="x", **pad)
        ef.columnconfigure(1, weight=1)
        self.venv = tk.StringVar(value=self.s["venv"])
        ttk.Label(ef, text="venv").grid(row=0, column=0, padx=8, pady=6, sticky="w")
        ttk.Entry(ef, textvariable=self.venv).grid(row=0, column=1, sticky="ew")
        ttk.Button(ef, text="เลือก...", command=lambda: self.pick(self.venv, self.refresh_lock)).grid(row=0, column=2, padx=6)
        self.lock_label = ttk.Label(ef, text="", foreground="gray")
        self.lock_label.grid(row=1, column=0, columnspan=3, sticky="w", padx=8, pady=(0, 6))

        # ---- job
        jf = ttk.LabelFrame(root, text="งาน")
        jf.pack(fill="x", **pad)
        jf.columnconfigure(1, weight=1)
        j = self.s["job"]
        self.folder, self.command, self.pull = tk.StringVar(value=j.get("folder", "")), tk.StringVar(value=j.get("command", "")), tk.StringVar(value=j.get("pull", "out"))
        rows = [("โฟลเดอร์งาน (โค้ด + ข้อมูล)", self.folder, True), ("คำสั่ง", self.command, False), ("โฟลเดอร์ผลที่ดึงกลับ", self.pull, False)]
        for r, (label, var, browse) in enumerate(rows):
            ttk.Label(jf, text=label).grid(row=r, column=0, padx=8, pady=3, sticky="w")
            ttk.Entry(jf, textvariable=var).grid(row=r, column=1, sticky="ew", pady=3)
            if browse:
                ttk.Button(jf, text="เลือก...", command=lambda v=var: self.pick(v)).grid(row=r, column=2, padx=6)
        saved = ttk.Frame(jf)
        saved.grid(row=0, column=3, rowspan=2, padx=(4, 8), sticky="n")
        ttk.Label(saved, text="งานที่บันทึกไว้").pack(anchor="w")
        self.preset = ttk.Combobox(saved, width=22, state="readonly", values=[p["name"] for p in self.s["jobs"]])
        self.preset.pack()
        self.preset.bind("<<ComboboxSelected>>", self.load_preset)
        ttk.Button(saved, text="บันทึกงานนี้", command=self.save_preset).pack(fill="x", pady=(4, 0))
        runbar = ttk.Frame(jf)
        runbar.grid(row=3, column=0, columnspan=4, sticky="w", padx=8, pady=(2, 8))
        self.mode = tk.StringVar(value="split" if j.get("split") else "same")
        ttk.Radiobutton(runbar, text="รันงานเดียวกันบนเครื่องที่เลือก", variable=self.mode, value="same").pack(side="left")
        ttk.Radiobutton(runbar, text="แบ่งงาน (ใส่ {i} กับ {n} ในคำสั่ง)", variable=self.mode, value="split").pack(side="left", padx=12)
        self.b_run = ttk.Button(runbar, text="▶  รันงาน", command=self.run_jobs)
        self.b_run.pack(side="left", padx=(12, 6))
        ttk.Button(runbar, text="■ หยุด", command=lambda: self.fix_selected("kill", only_busy=True)).pack(side="left")
        ttk.Button(runbar, text="เปิดโฟลเดอร์ผล", command=self.open_runs).pack(side="left", padx=6)

        # ---- issues + log side by side
        pw = ttk.PanedWindow(root, orient="vertical")
        pw.pack(fill="both", expand=True, **pad)
        isf = ttk.LabelFrame(pw, text="ปัญหา (error / warning จากทุกเครื่อง)")
        pw.add(isf, weight=1)
        self.itree = ttk.Treeview(isf, columns=("machine", "count", "fix"), height=5)
        for c, (t, w) in zip(("#0", "machine", "count", "fix"), [("ปัญหา", 520), ("เครื่อง", 100), ("ครั้ง", 50), ("วิธีแก้", 260)]):
            self.itree.heading(c, text=t, anchor="w")
            self.itree.column(c, width=w, stretch=c in ("#0", "fix"))
        self.itree.tag_configure("error", foreground="#b3261e")
        self.itree.tag_configure("warn", foreground="#9a5b00")
        self.itree.bind("<Double-1>", self.show_issue)
        ib = ttk.Frame(isf)
        ib.pack(fill="x", padx=8, pady=(6, 2))
        ttk.Button(ib, text="🔧 แก้ให้", command=self.fix_issue).pack(side="left")
        ttk.Button(ib, text="ล้างรายการ", command=self.clear_issues).pack(side="left", padx=6)
        ttk.Label(ib, text="เลือกปัญหาแล้วกด 'แก้ให้' · ดับเบิลคลิกเพื่อดูบรรทัดที่เกิดปัญหา", foreground="gray").pack(side="left", padx=6)
        self.itree.pack(fill="both", expand=True, padx=8, pady=(2, 6))

        lf = ttk.LabelFrame(pw, text="บันทึก")
        pw.add(lf, weight=2)
        self.log = tk.Text(lf, font=("Consolas", 10), wrap="word", height=10, background="#fbfbfb")
        sb = ttk.Scrollbar(lf, command=self.log.yview)
        self.log.configure(yscrollcommand=sb.set)
        sb.pack(side="right", fill="y", pady=6)
        self.log.pack(fill="both", expand=True, padx=(6, 0), pady=6)
        self.log.tag_configure("error", foreground="#b3261e")
        self.log.tag_configure("warn", foreground="#9a5b00")
        self.log.tag_configure("me", foreground="#3050a0")

        root.protocol("WM_DELETE_WINDOW", self.close)
        self.refresh_machines()
        root.after(100, self.pump)
        root.after(300, self.refresh_lock)
        root.after(DOCTOR_EVERY * 1000, self.tick)
        if not self.s["machines"]:
            self.say("", "เริ่มจากกด 'เพิ่มเครื่อง' ใส่ชื่อกับ Tailscale IP ที่เพื่อนส่งมา (ใส่ local เพื่อใช้เครื่องเราเอง)")

    # ---------- plumbing: worker threads talk to the window only through the queue
    def post(self, *item):
        self.q.put(item)

    def pump(self):
        try:
            while True:
                kind, *rest = self.q.get_nowait()
                getattr(self, "on_" + kind)(*rest)
        except queue.Empty:
            pass
        self.root.after(80, self.pump)

    def worker(self, m, what, fn):
        """run fn(out) for machine m in a thread; one task per machine at a time"""
        if m.name in self.busy:
            self.say(m.name, f"ยังทำ '{self.busy[m.name]}' อยู่ รอให้เสร็จก่อน", "warn")
            return
        self.busy[m.name] = what
        self.post("machine", m.name)
        out = lambda line: self.post("line", m.name, line)

        def go():
            try:
                fn(out)
            except b.BridgeError as e:
                self.post("issue", b.Issue(m.name, "error", str(e), None))
            except Exception as e:
                self.post("issue", b.Issue(m.name, "error", f"{type(e).__name__}: {e}", None))
            finally:
                self.post("done", m.name)
        threading.Thread(target=go, daemon=True).start()

    def on_line(self, name, line):
        c = b.classify(line)
        self.say(name, line, c[0] if c else None)

    def on_done(self, name):
        self.busy.pop(name, None)
        self.refresh_machines()

    def on_machine(self, name):
        self.refresh_machines()

    def on_info(self, name, info, issues):
        self.info[name] = info
        for key in [k for k, i in self.issues.items() if k[0] == name and getattr(i, "from_doctor", False)]:
            del self.issues[key]
        for i in issues:
            i.from_doctor = True
            self.on_issue(i, quiet=True)
        self.refresh_machines()
        self.refresh_issues()

    def on_issue(self, issue, quiet=False):
        new = issue.key not in self.issues
        self.issues[issue.key] = issue
        self.refresh_issues()
        if new and issue.level == "error" and not quiet:
            self.root.bell()
            if not self.root.focus_displayof():
                self.root.title("⚠ SIITec GPU Bridge (ฝั่งทีม)")

    def say(self, name, text, tag=None):
        prefix = f"[{name}] " if name else ""
        self.log.insert("end", prefix + text + "\n", tag or ())
        self.log.see("end")

    # ---------- data
    def machines_selected(self):
        names = set(self.mtree.selection())
        ms = b.machines(self.s)
        return [m for m in ms if m.name in names] or ms

    def get_lock(self):
        venv = self.venv.get().strip()
        if self.lock and self.lock_venv == venv:
            return self.lock
        self.lock, self.lock_venv = b.export_lock(venv), venv
        return self.lock

    def refresh_lock(self):
        self.s["venv"] = self.venv.get().strip()
        b.save_settings(self.s)
        self.lock = None

        def go():
            try:
                l = self.get_lock()
                torch = f" · {', '.join(l.torch)} ({l.backend})" if l.torch else " · ไม่มี torch"
                skip = f" · ข้าม {len(l.skipped)} แพ็กเกจที่ติดตั้งจากไฟล์/git" if l.skipped else ""
                self.post("locklabel", f"Python {l.python} · {len(l.packages)} แพ็กเกจ{torch}{skip} · env id {l.hash}", "gray")
            except b.BridgeError as e:
                self.post("locklabel", str(e), "#b3261e")
        threading.Thread(target=go, daemon=True).start()

    def on_locklabel(self, text, color):
        self.lock_label.configure(text=text, foreground=color)
        # the env column and the env issues need the lock: check again once it is known
        self.check([m for m in b.machines(self.s) if m.name not in self.busy])

    def refresh_machines(self):
        sel = self.mtree.selection()
        self.mtree.delete(*self.mtree.get_children())
        for m in b.machines(self.s):
            d = self.info.get(m.name)
            errs = [i for i in self.issues.values() if i.machine == m.name and i.level == "error"]
            warns = [i for i in self.issues.values() if i.machine == m.name and i.level == "warn"]
            if m.name in self.busy:
                state, tag = f"กำลัง{self.busy[m.name]}...", "ok"
            elif d is None:
                state, tag = ("ต่อไม่ได้" if errs else "ยังไม่ได้ตรวจ"), ("bad" if errs else "")
            else:
                state = "พร้อม" + (f" · error {len(errs)}" if errs else "") + (f" · warn {len(warns)}" if warns else "")
                tag = "bad" if errs else "warn" if warns else "ok"
            gpu = vram = disk = env = ""
            if d:
                g = d["gpus"][0] if d["gpus"] else None
                gpu = g["name"].replace("NVIDIA GeForce ", "") if g else "ไม่มี GPU"
                vram = f"{g['mem_used']}/{g['mem_total']} MB" if g else ""
                disk = f"{d['disk_free_gb']} GB"
                if self.lock:
                    e = next((e for e in d["envs"] if e["hash"] == self.lock.hash), None)
                    env = "ยังไม่ซิงก์" if not e or not e["ready"] else ("ตรง · cuda" if e["cuda"] else "ตรง · ไม่เห็น GPU" if self.lock.torch else "ตรง")
            self.mtree.insert("", "end", iid=m.name, text=m.name, values=(m.ip, state, gpu, vram, disk, env), tags=(tag,))
        for i in sel:
            if self.mtree.exists(i):
                self.mtree.selection_add(i)

    def refresh_issues(self):
        self.itree.delete(*self.itree.get_children())
        order = sorted(self.issues.values(), key=lambda i: (i.level != "error", i.machine))
        for n, i in enumerate(order):
            fix = b.FIXES[i.fix][0] if i.fix in b.FIXES else "-"
            self.itree.insert("", "end", iid=str(n), text=("⛔ " if i.level == "error" else "⚠ ") + i.title,
                              values=(i.machine, i.count, fix), tags=(i.level,))
        self.issue_order = order

    # ---------- machine actions
    def add_machine(self):
        name = simpledialog.askstring("เพิ่มเครื่อง", "ชื่อเครื่อง (a-z 0-9 _ -) เช่น bank, friend1", parent=self.root)
        if not name:
            return
        ip = simpledialog.askstring("เพิ่มเครื่อง", "Tailscale IP ของเครื่องนี้ (ขึ้นต้นด้วย 100.)\nหรือพิมพ์ local เพื่อใช้เครื่องเราเอง", parent=self.root)
        if not ip:
            return
        try:
            b.check_name(name.strip())
            ms = [m for m in b.machines(self.s) if m.name != name.strip()] + [b.Machine(name.strip(), ip.strip())]
            b.set_machines(self.s, ms)
        except b.BridgeError as e:
            messagebox.showerror("เพิ่มไม่ได้", str(e))
            return
        self.refresh_machines()
        self.check([b.Machine(name.strip(), ip.strip())])

    def remove_machine(self):
        names = self.mtree.selection()
        if names and messagebox.askyesno("ลบเครื่อง", f"ลบ {', '.join(names)} ออกจากรายการ? (ไม่แตะอะไรบนเครื่องนั้น)"):
            b.set_machines(self.s, [m for m in b.machines(self.s) if m.name not in names])
            for n in names:
                self.info.pop(n, None)
            self.issues = {k: v for k, v in self.issues.items() if k[0] not in names}
            self.refresh_machines()
            self.refresh_issues()

    def check(self, ms):
        lock = self.lock
        for m in ms:
            self.last_doctor[m.name] = time.time()
            self.worker(m, "ตรวจ", lambda out, m=m: self.post("info", m.name, *b.doctor(m, lock, lambda l: None)))

    def check_selected(self):
        self.check(self.machines_selected())

    def tick(self):
        idle = [m for m in b.machines(self.s) if m.name not in self.busy and time.time() - self.last_doctor.get(m.name, 0) > DOCTOR_EVERY - 5]
        self.check(idle)
        self.root.after(DOCTOR_EVERY * 1000, self.tick)

    def fix_selected(self, fix, only_busy=False):
        ms = self.machines_selected()
        if fix == "kill":
            # stopping goes on its own connection, alongside the job it stops
            for m in ms:
                if not only_busy or m.name in self.busy:
                    threading.Thread(target=lambda m=m: b.apply_fix("kill", m, None, lambda l: self.post("line", m.name, l)), daemon=True).start()
            return
        self.apply(fix, ms)

    def apply(self, fix, ms):
        try:
            lock = self.get_lock() if fix.startswith("env") else self.lock
        except b.BridgeError as e:
            messagebox.showerror("venv", str(e))
            return
        for m in ms:
            def task(out, m=m):
                out(f"แก้: {b.FIXES[fix][0]}")
                b.apply_fix(fix, m, lock, out)
                out("เสร็จ")
                self.post("info", m.name, *b.doctor(m, lock, lambda l: None))
            self.worker(m, "แก้", task)

    def compare_selected(self):
        try:
            lock = self.get_lock()
        except b.BridgeError as e:
            messagebox.showerror("venv", str(e))
            return
        self.say("", "รันชุดทดสอบเดียวกันบนเครื่องเรา (venv ต้นแบบ) ...", "me")

        def go():
            ref = b.fingerprint_local(lock.venv)
            self.post("line", "เครื่องเรา", f"อ้างอิง: {ref.get('gpu', 'CPU')} torch {ref.get('torch', '-')}")
            for m in self.machines_selected():
                self.worker(m, "เทียบผล", lambda out, m=m: self.post("compare", m.name, ref, b.fingerprint(m, lock, out)))
        threading.Thread(target=go, daemon=True).start()

    def on_compare(self, name, ref, other):
        if not other:
            self.on_issue(b.Issue(name, "error", "รันชุดทดสอบไม่ได้: ซิงก์ env ก่อน", "env-sync"))
            return
        diff = b.compare(ref, other)
        names = {"np64": "numpy fp64", "cpu32": "CPU fp32", "gpu32": "GPU fp32", "gpu16": "GPU fp16"}
        parts = [f"{names[k]} {'-' if v is None else f'{v:.2e}'}" for k, v in diff.items()]
        self.say(name, f"ต่างจากเครื่องเรามากสุด: {' · '.join(parts)} (การ์ด {other.get('gpu', 'ไม่มี')})", "me")
        limits = {"np64": 1e-9, "cpu32": 1e-3, "gpu32": 1e-3, "gpu16": 0.25}
        for k, v in diff.items():
            if v is not None and v > limits[k]:
                self.on_issue(b.Issue(name, "warn", f"ผล {names[k]} ต่างจากเครื่องเรา {v:.2e}: คะแนนอาจไม่ตรงกับที่วัดบนเครื่องเรา", None))
        if ref.get("cuda") and not other.get("cuda"):
            self.on_issue(b.Issue(name, "error", "torch บนเครื่องนี้มองไม่เห็น GPU", "env-sync"))

    def shell_selected(self):
        sel = self.mtree.selection()
        if len(sel) != 1:
            messagebox.showinfo("เปิด PowerShell", "เลือกเครื่องเดียวก่อน")
            return
        b.open_shell(b.find_machine(sel[0], self.s))

    # ---------- jobs
    def job_settings(self):
        self.s["job"] = {"folder": self.folder.get().strip().strip('"'), "command": self.command.get().strip(),
                         "pull": self.pull.get().strip(), "split": self.mode.get() == "split"}
        b.save_settings(self.s)
        return self.s["job"]

    def run_jobs(self):
        j = self.job_settings()
        if not Path(j["folder"]).is_dir() or not j["command"]:
            messagebox.showerror("งาน", "เลือกโฟลเดอร์งานและพิมพ์คำสั่งก่อน")
            return
        ms = [m for m in self.machines_selected()]
        if not ms:
            messagebox.showerror("งาน", "ยังไม่มีเครื่อง")
            return
        busy = [m.name for m in ms if m.name in self.busy]
        if busy:
            messagebox.showerror("งาน", f"{', '.join(busy)} ยังทำงานอื่นอยู่")
            return
        if j["split"] and "{i}" not in j["command"]:
            if not messagebox.askyesno("แบ่งงาน", "คำสั่งไม่มี {i} ทุกเครื่องจะได้งานเหมือนกัน รันต่อไหม?"):
                return
        try:
            lock = self.get_lock()
        except b.BridgeError as e:
            if not messagebox.askyesno("venv", f"{e}\n\nรันโดยไม่ใช้ env ที่ซิงก์ (ใช้ python ของเครื่องนั้น) ไหม?"):
                return
            lock = None
        n = len(ms)
        for i, m in enumerate(ms):
            def task(out, m=m, i=i):
                r = b.run_job(m, j["folder"], j["command"], j["pull"], lock, out, lambda iss: self.post("issue", iss),
                              index=i if j["split"] else 0, count=n if j["split"] else 1, runs=self.s["runs"])
                out(f"จบ: exit {r.code} · ผลอยู่ที่ {r.local_dir}")
                self.post("jobdone", m.name, r)
            self.worker(m, "รันงาน", task)

    def on_jobdone(self, name, r):
        if r.code == 0:
            self.say(name, "งานสำเร็จ", "me")
        if not self.root.focus_displayof():
            self.root.title(("✔ " if r.code == 0 else "⚠ ") + "SIITec GPU Bridge (ฝั่งทีม)")

    def open_runs(self):
        d = Path(self.s["runs"])
        d.mkdir(parents=True, exist_ok=True)
        os.startfile(d)

    def save_preset(self):
        name = simpledialog.askstring("บันทึกงาน", "ชื่องาน", parent=self.root, initialvalue=self.preset.get())
        if not name:
            return
        j = dict(self.job_settings(), name=name)
        self.s["jobs"] = [p for p in self.s["jobs"] if p["name"] != name] + [j]
        b.save_settings(self.s)
        self.preset.configure(values=[p["name"] for p in self.s["jobs"]])
        self.preset.set(name)

    def load_preset(self, _=None):
        p = next((p for p in self.s["jobs"] if p["name"] == self.preset.get()), None)
        if p:
            self.folder.set(p["folder"])
            self.command.set(p["command"])
            self.pull.set(p["pull"])
            self.mode.set("split" if p.get("split") else "same")

    # ---------- issues
    def selected_issue(self):
        sel = self.itree.selection()
        return self.issue_order[int(sel[0])] if sel else None

    def show_issue(self, _=None):
        i = self.selected_issue()
        if i:
            fix = b.FIXES[i.fix][0] if i.fix in b.FIXES else "ยังไม่มีวิธีแก้อัตโนมัติ: เปิด PowerShell ไปดูเอง หรือแก้โค้ด"
            messagebox.showinfo("ปัญหา", f"เครื่อง: {i.machine}\nเกิด {i.count} ครั้ง\n\n{i.title}\n\nบรรทัดที่เจอ:\n{i.detail or '-'}\n\nวิธีแก้: {fix}")

    def fix_issue(self):
        i = self.selected_issue()
        if not i:
            return
        if not i.fix:
            messagebox.showinfo("แก้ให้", "ปัญหานี้ยังไม่มีวิธีแก้อัตโนมัติ\nถ้าเป็น error ในโค้ด ให้แก้โค้ดแล้วรันใหม่ ถ้าเป็นเรื่องเครื่อง ให้กด 'เปิด PowerShell'")
            return
        if i.fix.startswith("admin:") or i.fix == "vram":
            if not messagebox.askyesno("ขอเพื่อน", f"{b.FIXES[i.fix][0]}\n\nเพื่อนต้องกดอนุมัติบนหน้าต่างของเขา ส่งคำขอเลยไหม?"):
                return
        self.issues.pop(i.key, None)
        self.refresh_issues()
        self.apply(i.fix, [b.find_machine(i.machine, self.s)])

    def clear_issues(self):
        self.issues.clear()
        self.refresh_issues()
        self.refresh_machines()
        self.root.title("SIITec GPU Bridge (ฝั่งทีม)")

    # ---------- misc
    def pick(self, var, then=None):
        d = filedialog.askdirectory(initialdir=var.get() or str(Path.home()))
        if d:
            var.set(d)
            if then:
                then()

    def close(self):
        if self.busy and not messagebox.askyesno("ยังมีงานอยู่", f"{', '.join(self.busy)} ยังทำงานอยู่ ปิดแล้วงานบนเครื่องนั้นจะหลุด ปิดเลยไหม?"):
            return
        self.job_settings()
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
    App(root)
    png = os.environ.get("BRIDGE_PREVIEW_PNG")
    if png:
        def shot():
            from PIL import ImageGrab
            root.update()
            x, y = root.winfo_rootx(), root.winfo_rooty()
            ImageGrab.grab((x, y, x + root.winfo_width(), y + root.winfo_height())).save(png)
            root.destroy()
        root.attributes("-topmost", True)
        root.after(int(os.environ.get("BRIDGE_PREVIEW_DELAY", "12000")), shot)
    root.mainloop()


if __name__ == "__main__":
    main()
