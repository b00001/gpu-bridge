"""SIITec GPU Bridge, our side, as a window over bridge.py: machines, the env template, jobs, every error or warning
from the machines as an issue with a fix button, and an embedded Discord-style group chat with file sharing.
python bridge_gui.py                       open the window
python bridge_gui.py --install-shortcuts   Desktop + Start Menu shortcuts that open it without a console"""
import datetime, io, os, queue, subprocess, sys, tempfile, threading, time
import tkinter as tk
from pathlib import Path
from tkinter import filedialog, messagebox, simpledialog, ttk

HERE = Path(__file__).resolve().parent
if str(HERE) not in sys.path:
    sys.path.insert(0, str(HERE))
import bridge as b
import chat

NO_WINDOW = b.NO_WINDOW
DOCTOR_EVERY = 180   # seconds between automatic health checks of idle machines
CHAT_POLL_MS = 1500  # local/HTTP chat poll interval
FRIEND_SYNC_EVERY = 6  # seconds between automatic SSH chat syncs for online friend machines
IMAGE_EXTS = {".png", ".jpg", ".jpeg", ".gif", ".bmp", ".webp"}

try:
    from PIL import Image, ImageGrab, ImageTk
    HAS_PIL = True
except Exception:
    HAS_PIL = False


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


def file_icon(name):
    ext = Path(name or "").suffix.lower()
    if ext in IMAGE_EXTS:
        return "🖼"
    if ext in {".py", ".ps1", ".bat", ".sh", ".js", ".ts", ".ipynb"}:
        return "🐍"
    if ext in {".pt", ".pth", ".onnx", ".safetensors", ".ckpt", ".bin", ".h5"}:
        return "🧠"
    if ext in {".zip", ".tgz", ".gz", ".tar", ".7z", ".rar"}:
        return "📦"
    if ext in {".csv", ".tsv", ".json", ".jsonl", ".xlsx", ".parquet"}:
        return "📊"
    return "📄"


class ChatPane:
    """Discord-style multi-channel group chat & file sharing widget embedded directly in Tkinter."""

    BG_SIDEBAR = "#2b2d31"
    BG_FEED = "#313338"
    BG_CARD = "#232428"
    BG_INPUT = "#383a40"
    BG_TOP = "#1e1f22"
    FG_TEXT = "#dbdee1"
    FG_MUTED = "#949ba4"
    FG_WHITE = "#ffffff"
    BLURPLE = "#5865f2"
    GREEN = "#23a55a"
    PURPLE = "#c084fc"
    GOLD = "#f0b232"
    RED = "#f23f43"

    def __init__(self, app, host_parent):
        self.app = app
        self.host_parent = host_parent
        self.popout_win = None
        self.server = None
        self.store = None
        self.channels = list(chat.DEFAULT_CHANNELS)
        self.current_channel = "general"
        self.messages = []          # all loaded messages
        self.known_ids = set()
        self.last_seq = 0
        self.unread = {}            # channel -> int
        self.total_unread = 0
        self.staged_files = []      # list of Path
        self._temp_pastes = []      # temporary clipboard files
        self._img_refs = []         # prevent PhotoImage GC
        self._thumb_cache = {}      # file_id -> PhotoImage or False
        self._thumb_loading = set()
        self._polling = False
        self._sync_busy = set()
        self._sync_paused = set()   # machines that failed SSH chat sync (reset when doctor succeeds)
        self._friend_chat_state = {}  # machine -> "พร้อม" | "เวอร์ชันเก่า" | "ออฟไลน์"
        self._last_friend_sync = 0

        cs = self.app.s["chat"]
        self.v_name = tk.StringVar(value=cs.get("name") or "team")
        self.v_mode = tk.StringVar(value=cs.get("mode") or "host")
        self.v_server = tk.StringVar(value=cs.get("server") or f"127.0.0.1:{chat.DEFAULT_PORT}")
        self.v_port = tk.StringVar(value=str(cs.get("port") or chat.DEFAULT_PORT))
        self.v_key = tk.StringVar(value=cs.get("key") or "")
        self.v_sync = tk.BooleanVar(value=bool(cs.get("sync_friends", True)))

        self.frame = tk.Frame(host_parent, bg=self.BG_FEED)
        self.frame.pack(fill="both", expand=True)
        self._build_ui()
        self.apply_connection(initial=True)

    def _build_ui(self):
        # ---- Top connection bar
        top = tk.Frame(self.frame, bg=self.BG_TOP, padx=10, pady=6)
        top.pack(fill="x")

        tk.Label(top, text="ชื่อ:", bg=self.BG_TOP, fg=self.FG_MUTED, font=("Leelawadee UI", 9)).pack(side="left")
        e_name = tk.Entry(top, textvariable=self.v_name, width=13, bg=self.BG_INPUT, fg=self.FG_WHITE,
                          insertbackground=self.FG_WHITE, relief="flat", font=("Leelawadee UI", 10))
        e_name.pack(side="left", padx=(4, 10), ipady=2)
        e_name.bind("<FocusOut>", lambda e: self.save_chat_config())

        tk.Radiobutton(top, text="เป็นเครื่องหลัก (Host)", variable=self.v_mode, value="host",
                       command=self._on_mode_toggle, bg=self.BG_TOP, fg=self.FG_TEXT, selectcolor=self.BG_SIDEBAR,
                       activebackground=self.BG_TOP, activeforeground=self.FG_WHITE, font=("Leelawadee UI", 9)).pack(side="left")
        tk.Radiobutton(top, text="เชื่อมเครื่องหลัก", variable=self.v_mode, value="client",
                       command=self._on_mode_toggle, bg=self.BG_TOP, fg=self.FG_TEXT, selectcolor=self.BG_SIDEBAR,
                       activebackground=self.BG_TOP, activeforeground=self.FG_WHITE, font=("Leelawadee UI", 9)).pack(side="left", padx=(4, 8))

        self.host_bar = tk.Frame(top, bg=self.BG_TOP)
        tk.Label(self.host_bar, text="พอร์ต:", bg=self.BG_TOP, fg=self.FG_MUTED, font=("Leelawadee UI", 9)).pack(side="left")
        tk.Entry(self.host_bar, textvariable=self.v_port, width=6, bg=self.BG_INPUT, fg=self.FG_WHITE,
                 insertbackground=self.FG_WHITE, relief="flat", font=("Consolas", 10)).pack(side="left", padx=(3, 6), ipady=2)
        self.b_copy_addr = tk.Button(self.host_bar, text="📋 คัดลอก IP ห้อง", command=self.copy_room_address,
                                     bg=self.BG_INPUT, fg=self.FG_WHITE, activebackground=self.BLURPLE,
                                     activeforeground=self.FG_WHITE, relief="flat", padx=8, pady=1, font=("Leelawadee UI", 9))
        self.b_copy_addr.pack(side="left", padx=(0, 6))
        tk.Checkbutton(self.host_bar, text="ซิงก์เพื่อน (SSH)", variable=self.v_sync, command=self.save_chat_config,
                       bg=self.BG_TOP, fg=self.FG_TEXT, selectcolor=self.BG_SIDEBAR,
                       activebackground=self.BG_TOP, activeforeground=self.FG_WHITE, font=("Leelawadee UI", 9)).pack(side="left")
        tk.Button(self.host_bar, text="🔄 ซิงก์ตอนนี้", command=lambda: self.sync_friends_now(manual=True),
                  bg=self.BG_INPUT, fg=self.FG_TEXT, relief="flat", padx=6, pady=1, font=("Leelawadee UI", 9)).pack(side="left", padx=(4, 6))

        self.client_bar = tk.Frame(top, bg=self.BG_TOP)
        tk.Label(self.client_bar, text="IP:Port เครื่องหลัก:", bg=self.BG_TOP, fg=self.FG_MUTED, font=("Leelawadee UI", 9)).pack(side="left")
        tk.Entry(self.client_bar, textvariable=self.v_server, width=20, bg=self.BG_INPUT, fg=self.FG_WHITE,
                 insertbackground=self.FG_WHITE, relief="flat", font=("Consolas", 10)).pack(side="left", padx=(4, 6), ipady=2)

        tk.Label(top, text="รหัสห้อง:", bg=self.BG_TOP, fg=self.FG_MUTED, font=("Leelawadee UI", 9)).pack(side="left", padx=(4, 2))
        tk.Entry(top, textvariable=self.v_key, width=8, show="•", bg=self.BG_INPUT, fg=self.FG_WHITE,
                 insertbackground=self.FG_WHITE, relief="flat", font=("Consolas", 10)).pack(side="left", padx=(0, 6), ipady=2)
        tk.Button(top, text="ใช้ค่านี้", command=self.apply_connection, bg=self.BLURPLE, fg=self.FG_WHITE,
                  activebackground="#4752c4", activeforeground=self.FG_WHITE, relief="flat", padx=8, pady=1,
                  font=("Leelawadee UI", 9, "bold")).pack(side="left")

        self.b_popout = tk.Button(top, text="⧉ แยกหน้าต่าง", command=self.toggle_popout,
                                  bg=self.BG_INPUT, fg=self.FG_TEXT, relief="flat", padx=8, pady=1, font=("Leelawadee UI", 9))
        self.b_popout.pack(side="right")
        self.lbl_status = tk.Label(top, text="● ...", bg=self.BG_TOP, fg=self.FG_MUTED, font=("Leelawadee UI", 9, "bold"))
        self.lbl_status.pack(side="right", padx=(0, 10))
        self._refresh_mode_bars()

        # ---- Main body: Sidebar (left) + Chat column (right)
        body = tk.Frame(self.frame, bg=self.BG_FEED)
        body.pack(fill="both", expand=True)

        sidebar = tk.Frame(body, bg=self.BG_SIDEBAR, width=215)
        sidebar.pack(side="left", fill="y")
        sidebar.pack_propagate(False)

        shdr = tk.Frame(sidebar, bg=self.BG_SIDEBAR, padx=10, pady=8)
        shdr.pack(fill="x")
        tk.Label(shdr, text="ห้องพูดคุย (CHANNELS)", bg=self.BG_SIDEBAR, fg=self.FG_MUTED,
                 font=("Leelawadee UI", 8, "bold")).pack(side="left")
        tk.Button(shdr, text="＋", command=self.prompt_new_channel, bg=self.BG_SIDEBAR, fg=self.FG_TEXT,
                  activebackground=self.BG_INPUT, activeforeground=self.FG_WHITE, relief="flat",
                  font=("Leelawadee UI", 10, "bold"), padx=4, pady=0).pack(side="right")

        self.chan_list = tk.Listbox(sidebar, bg=self.BG_SIDEBAR, fg=self.FG_TEXT, selectbackground="#404249",
                                    selectforeground=self.FG_WHITE, activestyle="none", relief="flat",
                                    highlightthickness=0, bd=0, font=("Leelawadee UI", 11))
        self.chan_list.pack(fill="x", padx=8, pady=(0, 8))
        self.chan_list.bind("<<ListboxSelect>>", self._on_channel_select)

        tk.Frame(sidebar, bg="#3f4147", height=1).pack(fill="x", padx=10, pady=4)
        tk.Label(sidebar, text="สถานะซิงก์เครื่องเพื่อน", bg=self.BG_SIDEBAR, fg=self.FG_MUTED,
                 font=("Leelawadee UI", 8, "bold"), anchor="w", padx=10).pack(fill="x", pady=(4, 2))
        self.lbl_friends = tk.Label(sidebar, text="ยังไม่มีเครื่องเพื่อน", bg=self.BG_SIDEBAR, fg=self.FG_MUTED,
                                    font=("Leelawadee UI", 9), justify="left", anchor="nw", padx=12, wraplength=190)
        self.lbl_friends.pack(fill="both", expand=True, pady=(0, 8))

        tk.Button(sidebar, text="📂 โฟลเดอร์ไฟล์ที่ดาวน์โหลด", command=self.open_downloads_dir,
                  bg=self.BG_CARD, fg=self.FG_TEXT, relief="flat", padx=8, pady=5,
                  font=("Leelawadee UI", 9)).pack(fill="x", padx=8, pady=(0, 8))

        # ---- Right chat column
        right = tk.Frame(body, bg=self.BG_FEED)
        right.pack(side="left", fill="both", expand=True)

        ch_bar = tk.Frame(right, bg=self.BG_FEED, padx=14, pady=7)
        ch_bar.pack(fill="x")
        self.lbl_channel = tk.Label(ch_bar, text="# general", bg=self.BG_FEED, fg=self.FG_WHITE,
                                    font=("Leelawadee UI", 12, "bold"))
        self.lbl_channel.pack(side="left")
        tk.Label(ch_bar, text="· ส่งข้อความ โค้ด รูปภาพ และไฟล์ได้เหมือน Discord (วางรูปจากคลิปบอร์ดกด Ctrl+V)",
                 bg=self.BG_FEED, fg=self.FG_MUTED, font=("Leelawadee UI", 9)).pack(side="left", padx=8)
        tk.Frame(right, bg="#26282c", height=1).pack(fill="x")

        # Message feed
        feed_wrap = tk.Frame(right, bg=self.BG_FEED)
        feed_wrap.pack(fill="both", expand=True)
        self.feed = tk.Text(feed_wrap, bg=self.BG_FEED, fg=self.FG_TEXT, wrap="word", relief="flat",
                            bd=0, padx=14, pady=10, font=("Leelawadee UI", 10), state="disabled",
                            cursor="arrow", selectbackground=self.BLURPLE)
        fsb = ttk.Scrollbar(feed_wrap, command=self.feed.yview)
        self.feed.configure(yscrollcommand=fsb.set)
        fsb.pack(side="right", fill="y")
        self.feed.pack(side="left", fill="both", expand=True)

        self.feed.tag_configure("sender_team", foreground="#7289da", font=("Leelawadee UI", 10, "bold"))
        self.feed.tag_configure("sender_friend", foreground="#2dc770", font=("Leelawadee UI", 10, "bold"))
        self.feed.tag_configure("sender_ai", foreground="#c084fc", font=("Leelawadee UI", 10, "bold"))
        self.feed.tag_configure("badge_team", background="#3b4270", foreground="#dbeafe", font=("Consolas", 8, "bold"))
        self.feed.tag_configure("badge_friend", background="#1f4d36", foreground="#bbf7d0", font=("Consolas", 8, "bold"))
        self.feed.tag_configure("badge_ai", background="#4c2869", foreground="#f3e8ff", font=("Consolas", 8, "bold"))
        self.feed.tag_configure("ts", foreground=self.FG_MUTED, font=("Consolas", 8))
        self.feed.tag_configure("body", foreground=self.FG_TEXT, font=("Leelawadee UI", 10), spacing1=2, spacing3=4)
        self.feed.tag_configure("system", foreground=self.FG_MUTED, font=("Leelawadee UI", 9, "italic"))

        # Staged files bar (hidden unless files are attached)
        self.staged_bar = tk.Frame(right, bg=self.BG_CARD, padx=12, pady=6)

        # Composer bar
        comp = tk.Frame(right, bg=self.BG_FEED, padx=12, pady=10)
        comp.pack(fill="x")
        cbox = tk.Frame(comp, bg=self.BG_INPUT, padx=6, pady=6)
        cbox.pack(fill="x")

        tk.Button(cbox, text="📎 แนบไฟล์", command=self.pick_files, bg="#4e5058", fg=self.FG_WHITE,
                  activebackground=self.BLURPLE, activeforeground=self.FG_WHITE, relief="flat",
                  padx=10, pady=4, font=("Leelawadee UI", 9, "bold")).pack(side="left", padx=(0, 4))
        tk.Button(cbox, text="📋 วางรูป/ไฟล์", command=self.paste_clipboard_attachment, bg="#4e5058", fg=self.FG_TEXT,
                  activebackground=self.BLURPLE, activeforeground=self.FG_WHITE, relief="flat",
                  padx=8, pady=4, font=("Leelawadee UI", 9)).pack(side="left", padx=(0, 8))

        self.b_send = tk.Button(cbox, text="ส่ง ➤", command=self.send_current, bg=self.BLURPLE, fg=self.FG_WHITE,
                                activebackground="#4752c4", activeforeground=self.FG_WHITE, relief="flat",
                                padx=14, pady=4, font=("Leelawadee UI", 10, "bold"))
        self.b_send.pack(side="right", padx=(8, 0))

        self.input = tk.Text(cbox, height=2, bg=self.BG_INPUT, fg=self.FG_WHITE, insertbackground=self.FG_WHITE,
                             relief="flat", bd=0, wrap="word", font=("Leelawadee UI", 10))
        self.input.pack(side="left", fill="x", expand=True)
        self.input.bind("<Return>", self._on_enter)
        self.input.bind("<Control-v>", self._on_ctrl_v)
        self.input.bind("<Control-V>", self._on_ctrl_v)

        self._refresh_channel_list()

    # ---------- mode, popout, config

    def _refresh_mode_bars(self):
        self.host_bar.pack_forget()
        self.client_bar.pack_forget()
        if self.v_mode.get() == "host":
            self.host_bar.pack(side="left")
        else:
            self.client_bar.pack(side="left")

    def _on_mode_toggle(self):
        self._refresh_mode_bars()
        self.apply_connection()

    def save_chat_config(self):
        cs = self.app.s["chat"]
        cs["name"] = self.v_name.get().strip() or "team"
        cs["mode"] = self.v_mode.get()
        cs["server"] = self.v_server.get().strip()
        try:
            cs["port"] = int(self.v_port.get().strip() or chat.DEFAULT_PORT)
        except ValueError:
            cs["port"] = chat.DEFAULT_PORT
            self.v_port.set(str(cs["port"]))
        cs["key"] = self.v_key.get().strip()
        cs["sync_friends"] = bool(self.v_sync.get())
        b.save_settings(self.app.s)
        return cs

    def apply_connection(self, initial=False):
        cs = self.save_chat_config()
        if self.server:
            self.server.stop()
            self.server = None
        # Reset local view cache when switching endpoints
        self.messages.clear()
        self.known_ids.clear()
        self.last_seq = 0
        self._thumb_cache.clear()
        self._render_current_channel()

        if cs["mode"] == "host":
            self.store = chat.ChatStore(cs["dir"])
            try:
                srv = chat.ChatServer(self.store, host="0.0.0.0", port=cs["port"], room_key=cs["key"])
                srv.start()
                self.server = srv
                addrs = self._host_addresses(srv.port)
                self.lbl_status.configure(text=f"● เปิดห้อง: {addrs[0]}", fg=self.GREEN)
            except OSError as e:
                # Port might already be served by another local process (e.g. `bridge.py chat serve`)
                self.lbl_status.configure(text=f"● ใช้พอร์ต {cs['port']} ร่วมกัน ({e.strerror or 'local'})", fg=self.GOLD)
        else:
            self.store = None
            self.lbl_status.configure(text=f"● กำลังเชื่อม {cs['server']} ...", fg=self.GOLD)
        self.poll_once()

    def _host_addresses(self, port):
        ips = chat.detect_ips()
        addrs = [f"{ip}:{port}" for ip in ips["tailscale"] + ips["lan"]]
        return addrs or [f"127.0.0.1:{port}"]

    def copy_room_address(self):
        port = int(self.v_port.get().strip() or chat.DEFAULT_PORT)
        addrs = self._host_addresses(port)
        best = addrs[0]
        self.app.root.clipboard_clear()
        self.app.root.clipboard_append(best)
        all_txt = ", ".join(addrs)
        messagebox.showinfo("คัดลอกที่อยู่ห้องแล้ว", f"คัดลอก {best} แล้ว\n\nที่อยู่ทั้งหมดของเครื่องนี้:\n{all_txt}\n\nให้คนในทีมวางในช่อง 'IP:Port เครื่องหลัก' แล้วเลือก 'เชื่อมเครื่องหลัก'")

    def toggle_popout(self):
        if self.popout_win and self.popout_win.winfo_exists():
            self._dock_back()
            return
        win = tk.Toplevel(self.app.root)
        win.title("💬 SIITec GPU Bridge — กลุ่มพูดคุย (Chat & Files)")
        win.geometry("940x680")
        win.minsize(760, 500)
        win.protocol("WM_DELETE_WINDOW", self._dock_back)
        self.popout_win = win
        self.frame.pack_forget()
        # Re-parenting in Tk requires recreating inside the Toplevel, so keep a placeholder in the tab and rebuild frame in Toplevel
        self._tab_placeholder = tk.Frame(self.host_parent, bg=self.BG_FEED)
        self._tab_placeholder.pack(fill="both", expand=True)
        tk.Label(self._tab_placeholder, text="หน้าต่างกลุ่มพูดคุยถูกแยกออกไปด้านนอกแล้ว", bg=self.BG_FEED,
                 fg=self.FG_TEXT, font=("Leelawadee UI", 12)).pack(pady=(120, 12))
        tk.Button(self._tab_placeholder, text="↙ นำกลับมาไว้ในแท็บนี้", command=self._dock_back,
                  bg=self.BLURPLE, fg=self.FG_WHITE, relief="flat", padx=14, pady=6,
                  font=("Leelawadee UI", 10, "bold")).pack()
        self.frame.destroy()
        self._img_refs.clear()
        self._thumb_cache.clear()
        self.frame = tk.Frame(win, bg=self.BG_FEED)
        self.frame.pack(fill="both", expand=True)
        self._build_ui()
        self.b_popout.configure(text="↙ รวมกลับในแท็บ")
        self._update_status_after_reparent()
        self._render_current_channel()
        self._refresh_staged_bar()
        self.clear_current_unread()

    def _dock_back(self):
        if hasattr(self, "_tab_placeholder") and self._tab_placeholder.winfo_exists():
            self._tab_placeholder.destroy()
        if self.popout_win and self.popout_win.winfo_exists():
            self.popout_win.destroy()
        self.popout_win = None
        if self.frame.winfo_exists():
            self.frame.destroy()
        self._img_refs.clear()
        self._thumb_cache.clear()
        self.frame = tk.Frame(self.host_parent, bg=self.BG_FEED)
        self.frame.pack(fill="both", expand=True)
        self._build_ui()
        self.b_popout.configure(text="⧉ แยกหน้าต่าง")
        self._update_status_after_reparent()
        self._render_current_channel()
        self._refresh_staged_bar()

    def _update_status_after_reparent(self):
        cs = self.app.s["chat"]
        if cs["mode"] == "host" and self.server:
            addrs = self._host_addresses(self.server.port)
            self.lbl_status.configure(text=f"● เปิดห้อง: {addrs[0]}", fg=self.GREEN)
        elif cs["mode"] == "client":
            self.lbl_status.configure(text=f"● เชื่อม: {cs['server']}", fg=self.GREEN)
        self._refresh_friends_label()

    def is_chat_visible(self):
        if self.popout_win and self.popout_win.winfo_exists():
            return True
        return self.app.is_chat_tab_active()

    # ---------- channels

    def _refresh_channel_list(self):
        self.chan_list.delete(0, "end")
        sel_idx = 0
        for idx, ch in enumerate(self.channels):
            u = self.unread.get(ch, 0)
            label = f"  # {ch}" + (f"   ({u})" if u else "")
            self.chan_list.insert("end", label)
            if u:
                self.chan_list.itemconfig(idx, fg=self.FG_WHITE)
            if ch == self.current_channel:
                sel_idx = idx
        if self.channels:
            self.chan_list.selection_set(sel_idx)
        self.lbl_channel.configure(text=f"# {self.current_channel}")

    def _on_channel_select(self, _=None):
        sel = self.chan_list.curselection()
        if not sel:
            return
        ch = self.channels[sel[0]]
        if ch != self.current_channel:
            self.current_channel = ch
            self.clear_current_unread()
            self._refresh_channel_list()
            self._render_current_channel()

    def clear_current_unread(self):
        u = self.unread.pop(self.current_channel, 0)
        if u:
            self.total_unread = sum(self.unread.values())
            self._refresh_channel_list()
            self.app.update_chat_tab_badge(self.total_unread)

    def prompt_new_channel(self):
        parent = self.popout_win if (self.popout_win and self.popout_win.winfo_exists()) else self.app.root
        name = simpledialog.askstring("สร้างห้องพูดคุยใหม่", "ชื่อห้อง (เช่น models, results, คุยทั่วไป):", parent=parent)
        if not name:
            return
        try:
            ch = chat.clean_channel(name)
        except chat.ChatError as e:
            messagebox.showerror("สร้างห้องไม่ได้", str(e), parent=parent)
            return

        def go():
            try:
                backend = self._backend()
                chans = backend.create_channel(ch)
                self.app.post("chat_channels", chans, ch)
            except Exception as e:
                self.app.post("chat_err", str(e))
        threading.Thread(target=go, daemon=True).start()

    def on_channels_created(self, chans, switch_to):
        for c in chans:
            if c not in self.channels:
                self.channels.append(c)
        if switch_to in self.channels:
            self.current_channel = switch_to
        self._refresh_channel_list()
        self._render_current_channel()

    # ---------- attachments & clipboard

    def pick_files(self):
        parent = self.popout_win if (self.popout_win and self.popout_win.winfo_exists()) else self.app.root
        paths = filedialog.askopenfilenames(title="เลือกไฟล์ที่จะส่งในห้องแชต", parent=parent)
        if paths:
            for p in paths:
                pp = Path(p)
                if pp.is_file() and pp not in self.staged_files:
                    self.staged_files.append(pp)
            self._refresh_staged_bar()

    def _on_ctrl_v(self, event=None):
        # If clipboard has an image or file drop list, attach it; otherwise let normal text paste run
        if self._try_stage_clipboard(quiet=True):
            return "break"
        return None

    def paste_clipboard_attachment(self):
        if not self._try_stage_clipboard(quiet=False):
            parent = self.popout_win if (self.popout_win and self.popout_win.winfo_exists()) else self.app.root
            messagebox.showinfo("วางรูป/ไฟล์", "ในคลิปบอร์ดตอนนี้ไม่มีรูปภาพหรือไฟล์ที่คัดลอกไว้\n(กด Win+Shift+S แคปหน้าจอ หรือ Copy ไฟล์จาก Explorer แล้วกดปุ่มนี้หรือ Ctrl+V ได้เลย)", parent=parent)

    def _try_stage_clipboard(self, quiet=True):
        if HAS_PIL:
            try:
                clip = ImageGrab.grabclipboard()
                if isinstance(clip, list):
                    added = False
                    for item in clip:
                        p = Path(item)
                        if p.is_file() and p not in self.staged_files:
                            self.staged_files.append(p)
                            added = True
                    if added:
                        self._refresh_staged_bar()
                        return True
                elif isinstance(clip, Image.Image):
                    fd, tmp_name = tempfile.mkstemp(prefix="clip_", suffix=".png")
                    os.close(fd)
                    p = Path(tmp_name)
                    clip.save(p, "PNG")
                    self._temp_pastes.append(p)
                    self.staged_files.append(p)
                    self._refresh_staged_bar()
                    return True
            except Exception:
                pass
        return False

    def _remove_staged(self, path):
        self.staged_files = [p for p in self.staged_files if p != path]
        self._refresh_staged_bar()

    def _refresh_staged_bar(self):
        for w in self.staged_bar.winfo_children():
            w.destroy()
        if not self.staged_files:
            self.staged_bar.pack_forget()
            return
        # Pack right above composer
        self.staged_bar.pack(fill="x", before=self.staged_bar.master.winfo_children()[-1])
        tk.Label(self.staged_bar, text="ไฟล์ที่จะส่ง:", bg=self.BG_CARD, fg=self.FG_MUTED,
                 font=("Leelawadee UI", 9, "bold")).pack(side="left", padx=(0, 8))
        for p in list(self.staged_files):
            chip = tk.Frame(self.staged_bar, bg=self.BG_INPUT, padx=6, pady=2)
            chip.pack(side="left", padx=3)
            sz = chat.format_size(p.stat().st_size) if p.exists() else "?"
            tk.Label(chip, text=f"{file_icon(p.name)} {p.name} ({sz})", bg=self.BG_INPUT, fg=self.FG_WHITE,
                     font=("Leelawadee UI", 9)).pack(side="left")
            tk.Button(chip, text="✕", command=lambda p=p: self._remove_staged(p), bg=self.BG_INPUT,
                      fg=self.FG_MUTED, activebackground=self.RED, activeforeground=self.FG_WHITE,
                      relief="flat", padx=3, pady=0, font=("Consolas", 8)).pack(side="left", padx=(4, 0))

    # ---------- sending & polling

    def _backend(self):
        cs = self.app.s["chat"]
        if cs["mode"] == "host" and self.store is not None:
            return self.store
        if cs["mode"] == "host":
            return b.chat_backend(self.app.s)
        return chat.ChatClient(cs["server"], room_key=cs.get("key", ""))

    def _on_enter(self, event):
        if event.state & 0x0001:   # Shift+Enter -> newline
            return None
        self.send_current()
        return "break"

    def send_current(self):
        text = self.input.get("1.0", "end-1c").strip()
        files = list(self.staged_files)
        if not text and not files:
            return
        cs = self.save_chat_config()
        sender = cs["name"]
        ch = self.current_channel
        self.input.delete("1.0", "end")
        self.staged_files.clear()
        self._refresh_staged_bar()
        self.b_send.configure(state="disabled", text="กำลังส่ง...")

        def go():
            try:
                backend = self._backend()
                backend.send_message(channel=ch, sender=sender, text=text, files=files, role="team")
                self.app.post("chat_sent_ok")
            except Exception as e:
                self.app.post("chat_send_fail", text, files, str(e))
        threading.Thread(target=go, daemon=True).start()

    def on_sent_ok(self):
        if self.b_send.winfo_exists():
            self.b_send.configure(state="normal", text="ส่ง ➤")
        self.poll_once()
        if self.v_mode.get() == "host" and self.v_sync.get():
            self.sync_friends_now(manual=False)

    def on_send_fail(self, text, files, err):
        if self.b_send.winfo_exists():
            self.b_send.configure(state="normal", text="ส่ง ➤")
        if not self.input.get("1.0", "end-1c").strip() and text:
            self.input.insert("1.0", text)
        for f in files:
            if f not in self.staged_files:
                self.staged_files.append(f)
        self._refresh_staged_bar()
        parent = self.popout_win if (self.popout_win and self.popout_win.winfo_exists()) else self.app.root
        messagebox.showerror("ส่งข้อความไม่สำเร็จ", err, parent=parent)

    def poll_once(self):
        if self._polling:
            return
        self._polling = True
        after = self.last_seq
        mode = self.v_mode.get()

        def go():
            try:
                backend = self._backend()
                st = backend.state(after=after)
                self.app.post("chat_state", mode, st, "")
            except Exception as e:
                self.app.post("chat_state", mode, None, str(e))
        threading.Thread(target=go, daemon=True).start()

    def on_poll_result(self, mode, st, err):
        self._polling = False
        if err or st is None:
            if mode == "client" and self.lbl_status.winfo_exists():
                self.lbl_status.configure(text="● ต่อเครื่องหลักไม่ได้", fg=self.RED)
            return
        if mode == "client" and self.lbl_status.winfo_exists():
            self.lbl_status.configure(text=f"● เชื่อมต่อแล้ว ({self.v_server.get().strip()})", fg=self.GREEN)

        ch_changed = False
        for c in st.get("channels") or []:
            if c not in self.channels:
                self.channels.append(c)
                ch_changed = True

        incoming = st.get("messages") or []
        added_current = []
        new_other = False
        my_name = self.v_name.get().strip()
        chat_visible = self.is_chat_visible()
        for m in incoming:
            mid = m.get("id")
            if not mid or mid in self.known_ids:
                continue
            self.known_ids.add(mid)
            self.messages.append(m)
            ch = m.get("channel", "general")
            from_other = m.get("sender") != my_name or m.get("role") != "team"
            if ch == self.current_channel:
                added_current.append(m)
                if not chat_visible and from_other and self.last_seq > 0:
                    self.unread[ch] = self.unread.get(ch, 0) + 1
                    new_other = True
            else:
                if self.last_seq > 0 and from_other:
                    self.unread[ch] = self.unread.get(ch, 0) + 1
                    new_other = True
                    ch_changed = True

        self.last_seq = max(self.last_seq, int(st.get("seq") or 0))
        if added_current:
            for m in added_current:
                self._append_message_widget(m)
            self.feed.see("end")
        if ch_changed or new_other:
            self._refresh_channel_list()
        if new_other:
            self.total_unread = sum(self.unread.values())
            self.app.update_chat_tab_badge(self.total_unread)

        # Periodic automatic SSH friend sync (Host mode only, online & idle friends only -> respects Rule 6)
        if self.v_mode.get() == "host" and self.v_sync.get():
            if time.time() - self._last_friend_sync >= FRIEND_SYNC_EVERY:
                self.sync_friends_now(manual=False)

    # ---------- SSH friend chat sync

    def mark_machine_online(self, name):
        self._sync_paused.discard(name)

    def sync_friends_now(self, manual=False):
        if self.v_mode.get() != "host" or not self.store:
            return
        self._last_friend_sync = time.time()
        remotes = [m for m in b.machines(self.app.s) if not m.local]
        if not remotes:
            self._refresh_friends_label()
            return
        for m in remotes:
            if m.name in self._sync_busy or m.name in self.app.busy:
                continue
            if not manual:
                # Rule 6: never retry unreachable machines in a background loop; only sync machines doctor confirmed online
                if m.name in self._sync_paused or not self.app.info.get(m.name):
                    continue
            self._sync_busy.add(m.name)

            def go(m=m):
                try:
                    res = b.chat_sync_machine(m, store=self.store, s=self.app.s, on_line=lambda l: None)
                    self.app.post("friend_chat_sync", m.name, res, "")
                except Exception as e:
                    self.app.post("friend_chat_sync", m.name, None, str(e))
            threading.Thread(target=go, daemon=True).start()

    def on_friend_sync_done(self, name, res, err):
        self._sync_busy.discard(name)
        if err or res is None:
            self._sync_paused.add(name)
            self._friend_chat_state[name] = "ต่อไม่ได้ (หยุดซิงก์อัตโนมัติ)"
        elif not res.get("enabled"):
            self._friend_chat_state[name] = "ยังไม่ได้อัปเดต .bat"
        else:
            self._sync_paused.discard(name)
            self._friend_chat_state[name] = "ซิงก์แล้ว ✔"
            if res.get("pulled"):
                self.poll_once()
        self._refresh_friends_label()

    def _refresh_friends_label(self):
        if not self.lbl_friends.winfo_exists():
            return
        remotes = [m for m in b.machines(self.app.s) if not m.local]
        if not remotes:
            self.lbl_friends.configure(text="ยังไม่มีเครื่องเพื่อนในรายการ")
            return
        lines = []
        for m in remotes:
            st = self._friend_chat_state.get(m.name)
            if not st:
                st = "พร้อมซิงก์" if self.app.info.get(m.name) else "รอตรวจเครื่อง"
            lines.append(f"• {m.name}: {st}")
        self.lbl_friends.configure(text="\n".join(lines))

    # ---------- message & attachment rendering

    def _bind_scroll(self, widget):
        widget.bind("<MouseWheel>", lambda e: self.feed.yview_scroll(int(-1 * (e.delta / 120)), "units"))
        for child in widget.winfo_children():
            self._bind_scroll(child)

    def _render_current_channel(self):
        if not self.feed.winfo_exists():
            return
        self.feed.configure(state="normal")
        self.feed.delete("1.0", "end")
        self._img_refs.clear()
        ch_msgs = [m for m in self.messages if m.get("channel", "general") == self.current_channel]
        if not ch_msgs:
            self.feed.insert("end", f"ยินดีต้อนรับสู่ห้อง #{self.current_channel} — พิมพ์ข้อความหรือแนบไฟล์ส่งให้ทุกคนในกลุ่มได้เลย!\n\n", "system")
            self.feed.configure(state="disabled")
            return
        for m in ch_msgs:
            self._insert_message_unlocked(m)
        self.feed.configure(state="disabled")
        self.feed.see("end")

    def _append_message_widget(self, m):
        if not self.feed.winfo_exists():
            return
        self.feed.configure(state="normal")
        # Clear empty-room placeholder if this is the first message in this channel
        if sum(1 for x in self.messages if x.get("channel", "general") == self.current_channel) == 1:
            self.feed.delete("1.0", "end")
        self._insert_message_unlocked(m)
        self.feed.configure(state="disabled")

    def _insert_message_unlocked(self, m):
        role = m.get("role") if m.get("role") in ("team", "friend", "ai") else "team"
        badge_txt = {"team": " TEAM ", "friend": " FRIEND ", "ai": " AI "}[role]
        ts_raw = m.get("ts") or ""
        ts_disp = ts_raw[11:16] if len(ts_raw) >= 16 else ts_raw
        if len(ts_raw) >= 10:
            ts_disp = f"{ts_raw[8:10]}/{ts_raw[5:7]} {ts_disp}"

        self.feed.insert("end", badge_txt, f"badge_{role}")
        self.feed.insert("end", f" {m.get('sender', '?')} ", f"sender_{role}")
        self.feed.insert("end", f" {ts_disp}\n", "ts")
        if m.get("text"):
            self.feed.insert("end", m["text"] + "\n", "body")

        for att in m.get("files") or []:
            fid = att.get("id", "")
            fname = att.get("name", "file")
            fsize = int(att.get("size") or 0)
            card = tk.Frame(self.feed, bg=self.BG_CARD, padx=10, pady=7, highlightbackground="#3f4147", highlightthickness=1)
            row = tk.Frame(card, bg=self.BG_CARD)
            row.pack(fill="x")
            tk.Label(row, text=f"{file_icon(fname)}  {fname}", bg=self.BG_CARD, fg=self.FG_WHITE,
                     font=("Leelawadee UI", 9, "bold")).pack(side="left")
            tk.Label(row, text=f"  ({chat.format_size(fsize)})", bg=self.BG_CARD, fg=self.FG_MUTED,
                     font=("Consolas", 8)).pack(side="left", padx=(0, 12))
            tk.Button(row, text="⬇ บันทึกเป็น...", command=lambda a=att: self.save_attachment_as(a),
                      bg=self.BLURPLE, fg=self.FG_WHITE, activebackground="#4752c4", activeforeground=self.FG_WHITE,
                      relief="flat", padx=8, pady=1, font=("Leelawadee UI", 8, "bold")).pack(side="right", padx=(4, 0))
            tk.Button(row, text="📂 ดาวน์โหลด & เปิดโฟลเดอร์", command=lambda a=att: self.download_and_reveal(a),
                      bg=self.BG_INPUT, fg=self.FG_TEXT, relief="flat", padx=8, pady=1,
                      font=("Leelawadee UI", 8)).pack(side="right")

            ext = Path(fname).suffix.lower()
            if ext in IMAGE_EXTS and 0 < fsize <= 8 * 1024 * 1024 and fid:
                img_lbl = tk.Label(card, bg=self.BG_CARD, fg=self.FG_MUTED, font=("Leelawadee UI", 8))
                img_lbl.pack(anchor="w", pady=(6, 0))
                cached = self._thumb_cache.get(fid)
                if cached:
                    img_lbl.configure(image=cached)
                    self._img_refs.append(cached)
                elif cached is None:
                    img_lbl.configure(text="กำลังโหลดพรีวิวรูปภาพ...")
                    self._load_thumbnail_async(fid, fname, img_lbl)

            self._bind_scroll(card)
            self.feed.window_create("end", window=card, padx=4, pady=3)
            self.feed.insert("end", "\n")
        self.feed.insert("end", "\n")

    def _load_thumbnail_async(self, fid, fname, label_widget):
        if fid in self._thumb_loading:
            return
        self._thumb_loading.add(fid)

        def go():
            try:
                backend = self._backend()
                dl_dir = self.downloads_dir() / ".thumbs"
                src = backend.download_file(fid, dl_dir)
                self.app.post("chat_thumb", fid, str(src), label_widget)
            except Exception:
                self.app.post("chat_thumb", fid, "", label_widget)
        threading.Thread(target=go, daemon=True).start()

    def on_thumb_ready(self, fid, local_path, label_widget):
        self._thumb_loading.discard(fid)
        if not local_path or not Path(local_path).is_file():
            self._thumb_cache[fid] = False
            if label_widget.winfo_exists():
                label_widget.destroy()
            return
        photo = None
        try:
            if HAS_PIL:
                im = Image.open(local_path)
                im.thumbnail((420, 250))
                photo = ImageTk.PhotoImage(im)
            elif Path(local_path).suffix.lower() in {".png", ".gif"}:
                raw = tk.PhotoImage(file=local_path)
                w, h = raw.width(), raw.height()
                scale = max(1, (w + 419) // 420, (h + 249) // 250)
                photo = raw.subsample(scale, scale) if scale > 1 else raw
        except Exception:
            photo = None
        self._thumb_cache[fid] = photo if photo else False
        if label_widget.winfo_exists():
            if photo:
                self._img_refs.append(photo)
                label_widget.configure(image=photo, text="")
                self._bind_scroll(label_widget)
            else:
                label_widget.destroy()

    def downloads_dir(self):
        d = Path.home() / "Downloads" / "siitec-chat"
        d.mkdir(parents=True, exist_ok=True)
        return d

    def open_downloads_dir(self):
        os.startfile(self.downloads_dir())

    def save_attachment_as(self, att):
        parent = self.popout_win if (self.popout_win and self.popout_win.winfo_exists()) else self.app.root
        fname = att.get("name") or "file"
        ext = Path(fname).suffix
        dest = filedialog.asksaveasfilename(
            parent=parent,
            title="บันทึกไฟล์จากแชต",
            initialdir=str(self.downloads_dir()),
            initialfile=fname,
            defaultextension=ext,
        )
        if not dest:
            return

        def go():
            try:
                backend = self._backend()
                with tempfile.TemporaryDirectory() as tmp:
                    got = backend.download_file(att["id"], tmp)
                    Path(dest).parent.mkdir(parents=True, exist_ok=True)
                    import shutil
                    shutil.copy2(got, dest)
                self.app.post("chat_dl_done", dest, False, "")
            except Exception as e:
                self.app.post("chat_dl_done", "", False, str(e))
        threading.Thread(target=go, daemon=True).start()

    def download_and_reveal(self, att):
        def go():
            try:
                backend = self._backend()
                out = backend.download_file(att["id"], self.downloads_dir())
                self.app.post("chat_dl_done", str(out), True, "")
            except Exception as e:
                self.app.post("chat_dl_done", "", False, str(e))
        threading.Thread(target=go, daemon=True).start()

    def on_download_done(self, path, reveal, err):
        parent = self.popout_win if (self.popout_win and self.popout_win.winfo_exists()) else self.app.root
        if err:
            messagebox.showerror("ดาวน์โหลดไม่สำเร็จ", err, parent=parent)
            return
        if reveal and path:
            subprocess.Popen(["explorer.exe", f"/select,{Path(path)}"], creationflags=NO_WINDOW)

    def shutdown(self):
        if self.server:
            self.server.stop()
            self.server = None
        for p in self._temp_pastes:
            try:
                p.unlink(missing_ok=True)
            except Exception:
                pass


class App:
    def __init__(self, root):
        self.root, self.s, self.q = root, b.load_settings(), queue.Queue()
        self.busy = {}            # machine name -> what it is doing
        self.info = {}            # machine name -> last doctor info
        self.issues = {}          # (machine, title) -> Issue
        self.lock, self.lock_venv = None, None
        self.last_doctor = {}
        root.title("SIITec GPU Bridge (ฝั่งทีม)")
        root.geometry("1080x850")
        root.minsize(920, 700)
        st = ttk.Style()
        st.configure(".", font=("Leelawadee UI", 10))
        st.configure("Treeview", rowheight=24)
        st.configure("Treeview.Heading", font=("Leelawadee UI", 10, "bold"))
        st.configure("TNotebook.Tab", font=("Leelawadee UI", 10, "bold"), padding=(14, 5))
        pad = {"padx": 10, "pady": 4}

        # Top-level tabs: GPU Bridge & Group Chat
        self.tabs = ttk.Notebook(root)
        self.tabs.pack(fill="both", expand=True, padx=6, pady=6)
        self.bridge_tab = ttk.Frame(self.tabs)
        self.chat_tab = ttk.Frame(self.tabs)
        self.tabs.add(self.bridge_tab, text="🖥  เครื่องและงาน (GPU Bridge)")
        self.tabs.add(self.chat_tab, text="💬  กลุ่มพูดคุย (Chat & Files)")
        self.tabs.bind("<<NotebookTabChanged>>", self._on_tab_changed)

        # ---- machines
        mf = ttk.LabelFrame(self.bridge_tab, text="เครื่อง")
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
        ef = ttk.LabelFrame(self.bridge_tab, text="env ต้นแบบ (venv บนเครื่องเรา ที่จะก๊อปไปทุกเครื่อง)")
        ef.pack(fill="x", **pad)
        ef.columnconfigure(1, weight=1)
        self.venv = tk.StringVar(value=self.s["venv"])
        ttk.Label(ef, text="venv").grid(row=0, column=0, padx=8, pady=6, sticky="w")
        ttk.Entry(ef, textvariable=self.venv).grid(row=0, column=1, sticky="ew")
        ttk.Button(ef, text="เลือก...", command=lambda: self.pick(self.venv, self.refresh_lock)).grid(row=0, column=2, padx=6)
        self.lock_label = ttk.Label(ef, text="", foreground="gray")
        self.lock_label.grid(row=1, column=0, columnspan=3, sticky="w", padx=8, pady=(0, 6))

        # ---- job
        jf = ttk.LabelFrame(self.bridge_tab, text="งาน")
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
        pw = ttk.PanedWindow(self.bridge_tab, orient="vertical")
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

        # ---- embedded Discord-style group chat
        self.chat_pane = ChatPane(self, self.chat_tab)

        root.protocol("WM_DELETE_WINDOW", self.close)
        self.refresh_machines()
        root.after(100, self.pump)
        root.after(300, self.refresh_lock)
        root.after(CHAT_POLL_MS, self.chat_tick)
        root.after(DOCTOR_EVERY * 1000, self.tick)
        if not self.s["machines"]:
            self.say("", "เริ่มจากกด 'เพิ่มเครื่อง' ใส่ชื่อกับ Tailscale IP ที่เพื่อนส่งมา (ใส่ local เพื่อใช้เครื่องเราเอง)")

    # ---------- chat tab plumbing
    def is_chat_tab_active(self):
        try:
            return self.tabs.index(self.tabs.select()) == 1
        except Exception:
            return False

    def _on_tab_changed(self, _=None):
        if self.is_chat_tab_active():
            self.chat_pane.clear_current_unread()
            self.update_chat_tab_badge(self.chat_pane.total_unread)

    def update_chat_tab_badge(self, unread_count):
        label = f"💬  กลุ่มพูดคุย ({unread_count} ใหม่)" if unread_count else "💬  กลุ่มพูดคุย (Chat & Files)"
        self.tabs.tab(self.chat_tab, text=label)
        if unread_count and not self.root.focus_displayof():
            self.root.title(f"💬 ({unread_count}) SIITec GPU Bridge (ฝั่งทีม)")

    def chat_tick(self):
        self.chat_pane.poll_once()
        self.root.after(CHAT_POLL_MS, self.chat_tick)

    def on_chat_state(self, mode, st, err):
        self.chat_pane.on_poll_result(mode, st, err)

    def on_chat_sent_ok(self):
        self.chat_pane.on_sent_ok()

    def on_chat_send_fail(self, text, files, err):
        self.chat_pane.on_send_fail(text, files, err)

    def on_chat_channels(self, chans, switch_to):
        self.chat_pane.on_channels_created(chans, switch_to)

    def on_chat_err(self, err):
        messagebox.showerror("กลุ่มพูดคุย", err)

    def on_chat_thumb(self, fid, path, lbl):
        self.chat_pane.on_thumb_ready(fid, path, lbl)

    def on_chat_dl_done(self, path, reveal, err):
        self.chat_pane.on_download_done(path, reveal, err)

    def on_friend_chat_sync(self, name, res, err):
        self.chat_pane.on_friend_sync_done(name, res, err)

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
        if info:
            self.chat_pane.mark_machine_online(name)
        for key in [k for k, i in self.issues.items() if k[0] == name and getattr(i, "from_doctor", False)]:
            del self.issues[key]
        for i in issues:
            i.from_doctor = True
            self.on_issue(i, quiet=True)
        self.refresh_machines()
        self.refresh_issues()
        self.chat_pane._refresh_friends_label()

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
        self.chat_pane._refresh_friends_label()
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
            self.chat_pane._refresh_friends_label()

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
        self.chat_pane.save_chat_config()
        self.chat_pane.shutdown()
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
    app = App(root)
    if "--chat" in sys.argv:
        app.tabs.select(app.chat_tab)
    png = os.environ.get("BRIDGE_PREVIEW_PNG")
    if png:
        def shot():
            from PIL import ImageGrab
            root.update()
            x, y = root.winfo_rootx(), root.winfo_rooty()
            ImageGrab.grab((x, y, x + root.winfo_width(), y + root.winfo_height())).save(png)
            app.chat_pane.shutdown()
            root.destroy()
        root.attributes("-topmost", True)
        root.after(int(os.environ.get("BRIDGE_PREVIEW_DELAY", "12000")), shot)
    root.mainloop()


if __name__ == "__main__":
    main()
