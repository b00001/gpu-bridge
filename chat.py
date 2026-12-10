"""SIITec GPU Bridge group chat + file sharing (Discord-style channels, messages, attachments).

Pure Python stdlib:
- ChatStore: persistent append-only room storage (channels.json, messages.jsonl, files/<id>/<name>)
- ChatServer: ThreadingHTTPServer over Tailscale / LAN / localhost with streaming binary uploads & downloads
- ChatClient: HTTP client with the exact same interface as ChatStore
"""
import datetime, hashlib, ipaddress, json, mimetypes, os, re, shutil, socket, threading, time, urllib.error, urllib.parse, urllib.request, uuid
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

DEFAULT_CHANNELS = ["general", "files", "jobs"]
DEFAULT_PORT = 8765
AUTO_SYNC_MAX_BYTES = 5 * 1024 * 1024   # auto-push attachments <= 5 MB over SSH; larger ones pull on click (.want)
CHUNK_SIZE = 65536


class ChatError(Exception):
    pass


def now_ms():
    return int(time.time() * 1000)


def iso_now():
    return datetime.datetime.now().astimezone().isoformat(timespec="seconds")


def new_msg_id(ts_ms=None):
    return f"{ts_ms or now_ms():013d}-{uuid.uuid4().hex[:6]}"


def clean_channel(name):
    s = (name or "").strip().lstrip("#").lower()
    s = re.sub(r"\s+", "-", s)
    if not re.fullmatch(r"[a-z0-9_\u0E00-\u0E7F-]{1,28}", s):
        raise ChatError("ชื่อห้องใช้ได้แค่ตัวอักษร ตัวเลข _ - ยาวไม่เกิน 28 ตัว")
    return s


def clean_filename(name):
    base = Path(name or "file.bin").name.strip()
    base = re.sub(r'[\x00-\x1f<>:"/\\|?*]', "_", base)
    return (base or "file.bin")[:180]


def format_size(n):
    n = int(n or 0)
    if n < 1024:
        return f"{n} B"
    if n < 1024 * 1024:
        return f"{n / 1024:.1f} KB"
    if n < 1024 * 1024 * 1024:
        return f"{n / (1024 * 1024):.1f} MB"
    return f"{n / (1024 * 1024 * 1024):.2f} GB"


def is_allowed_ip(addr):
    """Allow loopback, Tailscale CGNAT/ULA (100.64.0.0/10, fd7a:115c:a1e0::/48), and private LAN addresses."""
    try:
        ip = ipaddress.ip_address(addr.split("%")[0])
        if ip.is_loopback or ip.is_private or ip.is_link_local:
            return True
        if ip.version == 4 and ip in ipaddress.ip_network("100.64.0.0/10"):
            return True
        if ip.version == 6 and ip in ipaddress.ip_network("fd7a:115c:a1e0::/48"):
            return True
    except ValueError:
        pass
    return False


def detect_ips():
    """Return {'tailscale': [...], 'lan': [...]} IPv4 addresses on this machine."""
    ts, lan = [], []
    seen = set()
    candidates = []
    try:
        _, _, ips = socket.gethostbyname_ex(socket.gethostname())
        candidates.extend(ips)
    except OSError:
        pass
    for target in ("100.100.100.100", "192.168.1.1", "10.0.0.1"):
        try:
            s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
            s.connect((target, 80))
            candidates.append(s.getsockname()[0])
            s.close()
        except OSError:
            pass
    # Also check tailscale CLI if installed
    ts_exe = Path(os.environ.get("ProgramFiles", "C:/Program Files")) / "Tailscale" / "tailscale.exe"
    if ts_exe.exists():
        try:
            import subprocess
            r = subprocess.run([str(ts_exe), "ip", "-4"], capture_output=True, text=True, timeout=2,
                               creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0))
            if r.returncode == 0:
                candidates.extend(l.strip() for l in r.stdout.splitlines() if l.strip())
        except Exception:
            pass
    for ip_str in candidates:
        if ip_str in seen:
            continue
        seen.add(ip_str)
        try:
            ip = ipaddress.ip_address(ip_str)
            if ip.version != 4 or ip.is_loopback or ip.is_link_local:
                continue
            if ip in ipaddress.ip_network("100.64.0.0/10"):
                ts.append(ip_str)
            elif ip.is_private:
                lan.append(ip_str)
        except ValueError:
            pass
    return {"tailscale": ts, "lan": lan}


# ---------------------------------------------------------------- persistent local store

class ChatStore:
    def __init__(self, root_dir):
        self.root = Path(root_dir).expanduser().resolve()
        self.files_dir = self.root / "files"
        self.channels_file = self.root / "channels.json"
        self.messages_file = self.root / "messages.jsonl"
        self._lock = threading.RLock()
        self.root.mkdir(parents=True, exist_ok=True)
        self.files_dir.mkdir(parents=True, exist_ok=True)
        self._channels = []
        self._messages = []        # ordered list of dicts, each gets runtime 'seq'
        self._by_id = {}
        self._files = {}           # file_id -> {id, name, size, sha256, mime, path}
        self._seq = 0
        self._mtime = (0, 0)
        self._reload_unlocked(force=True)

    def _reload_unlocked(self, force=False):
        c_mt = self.channels_file.stat().st_mtime_ns if self.channels_file.exists() else 0
        m_mt = self.messages_file.stat().st_mtime_ns if self.messages_file.exists() else 0
        if not force and (c_mt, m_mt) == self._mtime:
            return
        chans = list(DEFAULT_CHANNELS)
        if self.channels_file.exists():
            try:
                saved = json.loads(self.channels_file.read_text(encoding="utf-8"))
                for c in saved:
                    cc = clean_channel(c)
                    if cc not in chans:
                        chans.append(cc)
            except Exception:
                pass
        else:
            self.channels_file.write_text(json.dumps(chans, ensure_ascii=False, indent=1), encoding="utf-8")

        msgs, by_id = [], {}
        if self.messages_file.exists():
            for raw in self.messages_file.read_text(encoding="utf-8", errors="replace").splitlines():
                raw = raw.strip()
                if not raw:
                    continue
                try:
                    m = json.loads(raw)
                except json.JSONDecodeError:
                    continue
                mid = m.get("id")
                if not mid or mid in by_id:
                    continue
                ch = m.get("channel", "general")
                if ch not in chans:
                    chans.append(ch)
                by_id[mid] = m
                msgs.append(m)
                for f in m.get("files") or []:
                    fid = f.get("id")
                    if fid:
                        p = self._locate_file(fid, f.get("name", ""))
                        self._files[fid] = dict(f, path=str(p) if p else "")

        # Scan files_dir for recently uploaded (not-yet-attached) files too
        if self.files_dir.exists():
            for d in self.files_dir.iterdir():
                if d.is_dir() and d.name not in self._files:
                    children = [p for p in d.iterdir() if p.is_file() and not p.name.endswith(".meta.json")]
                    if children:
                        p = children[0]
                        meta_p = d / ".meta.json"
                        meta = {}
                        if meta_p.exists():
                            try:
                                meta = json.loads(meta_p.read_text(encoding="utf-8"))
                            except Exception:
                                pass
                        self._files[d.name] = {
                            "id": d.name,
                            "name": meta.get("name") or p.name,
                            "size": p.stat().st_size,
                            "sha256": meta.get("sha256", ""),
                            "mime": meta.get("mime") or mimetypes.guess_type(p.name)[0] or "application/octet-stream",
                            "path": str(p),
                        }

        msgs.sort(key=lambda x: x.get("id", ""))
        for idx, m in enumerate(msgs, 1):
            m["seq"] = idx
        self._channels = chans
        self._messages = msgs
        self._by_id = by_id
        self._seq = len(msgs)
        c_mt = self.channels_file.stat().st_mtime_ns if self.channels_file.exists() else 0
        m_mt = self.messages_file.stat().st_mtime_ns if self.messages_file.exists() else 0
        self._mtime = (c_mt, m_mt)

    def _locate_file(self, fid, name=""):
        d = self.files_dir / fid
        if not d.is_dir():
            return None
        if name and (d / clean_filename(name)).is_file():
            return d / clean_filename(name)
        for p in d.iterdir():
            if p.is_file() and p.name != ".meta.json":
                return p
        return None

    def state(self, after=0, channel=None, limit=0):
        with self._lock:
            self._reload_unlocked()
            msgs = [m for m in self._messages if m["seq"] > after]
            if channel:
                ch = clean_channel(channel)
                msgs = [m for m in msgs if m.get("channel") == ch]
            if limit and limit > 0:
                msgs = msgs[-limit:]
            return {"channels": list(self._channels), "messages": [dict(m) for m in msgs], "seq": self._seq}

    def create_channel(self, name):
        ch = clean_channel(name)
        with self._lock:
            self._reload_unlocked()
            if ch not in self._channels:
                self._channels.append(ch)
                self.channels_file.write_text(json.dumps(self._channels, ensure_ascii=False, indent=1), encoding="utf-8")
                self._mtime = (self.channels_file.stat().st_mtime_ns, self._mtime[1])
            return list(self._channels)

    def store_file_stream(self, stream, filename, length=None, file_id=None):
        safe = clean_filename(filename)
        fid = file_id if (file_id and re.fullmatch(r"[A-Za-z0-9_-]{6,40}", file_id)) else (
            datetime.datetime.now().strftime("%m%d%H%M%S") + "-" + uuid.uuid4().hex[:8]
        )
        with self._lock:
            existing = self._locate_file(fid, safe)
            if existing and existing.is_file():
                info = self._files.get(fid)
                if info:
                    return {k: info[k] for k in ("id", "name", "size", "sha256", "mime") if k in info}
        d = self.files_dir / fid
        d.mkdir(parents=True, exist_ok=True)
        dest = d / safe
        tmp = d / (safe + ".part")
        h = hashlib.sha256()
        total = 0
        remaining = length
        with open(tmp, "wb") as out:
            while True:
                to_read = CHUNK_SIZE if remaining is None else min(CHUNK_SIZE, remaining)
                if to_read <= 0:
                    break
                chunk = stream.read(to_read)
                if not chunk:
                    break
                out.write(chunk)
                h.update(chunk)
                total += len(chunk)
                if remaining is not None:
                    remaining -= len(chunk)
        tmp.replace(dest)
        mime = mimetypes.guess_type(safe)[0] or "application/octet-stream"
        meta = {"id": fid, "name": safe, "size": total, "sha256": h.hexdigest(), "mime": mime}
        (d / ".meta.json").write_text(json.dumps(meta, ensure_ascii=False), encoding="utf-8")
        with self._lock:
            self._files[fid] = dict(meta, path=str(dest))
        return meta

    def upload_file(self, path, file_id=None):
        p = Path(path)
        if not p.is_file():
            raise ChatError(f"ไม่พบไฟล์ {p}")
        with open(p, "rb") as f:
            return self.store_file_stream(f, p.name, length=p.stat().st_size, file_id=file_id)

    def file_path(self, file_id):
        if not re.fullmatch(r"[A-Za-z0-9_-]{6,40}", file_id or ""):
            return None, None
        with self._lock:
            self._reload_unlocked()
            info = self._files.get(file_id)
            p = Path(info["path"]) if info and info.get("path") else self._locate_file(file_id)
            if p and p.is_file():
                if not info:
                    info = {"id": file_id, "name": p.name, "size": p.stat().st_size,
                            "mime": mimetypes.guess_type(p.name)[0] or "application/octet-stream"}
                return p, info
        return None, None

    def download_file(self, file_id, dest_dir):
        src, info = self.file_path(file_id)
        if not src:
            raise ChatError(f"ไม่พบไฟล์รหัส {file_id}")
        dest_dir = Path(dest_dir)
        dest_dir.mkdir(parents=True, exist_ok=True)
        out = dest_dir / clean_filename(info.get("name") or src.name)
        if out.resolve() != src.resolve():
            shutil.copy2(src, out)
        return out

    def send_message(self, channel, sender, text="", files=None, role="team", msg_id=None, ts=None):
        ch = clean_channel(channel or "general")
        sender = (sender or "team").strip()[:32] or "team"
        role = role if role in ("team", "friend", "ai") else "team"
        text = (text or "").replace("\r\n", "\n").strip()
        clean_files = []
        for f in files or []:
            if isinstance(f, (str, Path)):
                clean_files.append(self.upload_file(f))
            elif isinstance(f, dict) and f.get("id"):
                clean_files.append({
                    "id": str(f["id"]),
                    "name": clean_filename(f.get("name", "file")),
                    "size": int(f.get("size", 0)),
                    "sha256": str(f.get("sha256", "")),
                    "mime": str(f.get("mime") or mimetypes.guess_type(f.get("name", ""))[0] or "application/octet-stream"),
                })
        if not text and not clean_files:
            raise ChatError("ข้อความว่างและไม่มีไฟล์แนบ")
        with self._lock:
            self._reload_unlocked()
            if msg_id and msg_id in self._by_id:
                return dict(self._by_id[msg_id])
            if ch not in self._channels:
                self._channels.append(ch)
                self.channels_file.write_text(json.dumps(self._channels, ensure_ascii=False, indent=1), encoding="utf-8")
            mid = msg_id if (msg_id and re.fullmatch(r"[0-9a-zA-Z_-]{8,40}", msg_id)) else new_msg_id()
            rec = {
                "id": mid,
                "channel": ch,
                "sender": sender,
                "role": role,
                "ts": ts or iso_now(),
                "text": text,
                "files": clean_files,
            }
            with open(self.messages_file, "a", encoding="utf-8") as fp:
                fp.write(json.dumps(rec, ensure_ascii=False) + "\n")
            for cf in clean_files:
                if cf["id"] not in self._files:
                    p = self._locate_file(cf["id"], cf["name"])
                    self._files[cf["id"]] = dict(cf, path=str(p) if p else "")
            # Maintain ID ordering & sequence numbers
            self._by_id[mid] = rec
            self._messages.append(rec)
            self._messages.sort(key=lambda x: x.get("id", ""))
            for idx, m in enumerate(self._messages, 1):
                m["seq"] = idx
            self._seq = len(self._messages)
            self._mtime = (
                self.channels_file.stat().st_mtime_ns if self.channels_file.exists() else 0,
                self.messages_file.stat().st_mtime_ns if self.messages_file.exists() else 0,
            )
            return dict(rec)


# ---------------------------------------------------------------- HTTP server (Tailscale / LAN / localhost)

class ChatServer:
    def __init__(self, store, host="0.0.0.0", port=DEFAULT_PORT, room_key=""):
        self.store = store
        self.host = host
        self.port = int(port)
        self.room_key = (room_key or "").strip()
        self._httpd = None
        self._thread = None

    def start(self):
        if self._httpd:
            return
        server_ref = self

        class Handler(BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"

            def log_message(self, fmt, *args):
                pass

            def _reply_json(self, code, payload):
                raw = json.dumps(payload, ensure_ascii=False).encode("utf-8")
                self.send_response(code)
                self.send_header("Content-Type", "application/json; charset=utf-8")
                self.send_header("Content-Length", str(len(raw)))
                self.send_header("Connection", "close")
                self.end_headers()
                self.wfile.write(raw)

            def _auth(self):
                client_ip = self.client_address[0]
                if not is_allowed_ip(client_ip):
                    self._reply_json(403, {"error": "รับเฉพาะการเชื่อมต่อจาก Tailscale หรือ LAN เดียวกัน"})
                    return False
                if server_ref.room_key:
                    got = self.headers.get("X-Siitec-Key", "")
                    if got != server_ref.room_key:
                        self._reply_json(401, {"error": "รหัสห้องแชตไม่ถูกต้อง"})
                        return False
                return True

            def _read_json(self):
                n = int(self.headers.get("Content-Length") or 0)
                raw = self.rfile.read(n) if n > 0 else b"{}"
                return json.loads(raw.decode("utf-8"))

            def do_GET(self):
                if not self._auth():
                    return
                parsed = urllib.parse.urlparse(self.path)
                qs = urllib.parse.parse_qs(parsed.query)
                try:
                    if parsed.path == "/api/ping":
                        self._reply_json(200, {"ok": True, "seq": server_ref.store.state(after=10**9)["seq"]})
                    elif parsed.path == "/api/state":
                        after = int((qs.get("after") or ["0"])[0])
                        channel = (qs.get("channel") or [None])[0]
                        limit = int((qs.get("limit") or ["0"])[0])
                        self._reply_json(200, server_ref.store.state(after=after, channel=channel, limit=limit))
                    elif parsed.path.startswith("/api/files/"):
                        fid = urllib.parse.unquote(parsed.path[len("/api/files/"):]).split("/")[0]
                        p, info = server_ref.store.file_path(fid)
                        if not p:
                            self._reply_json(404, {"error": f"ไม่พบไฟล์ {fid}"})
                            return
                        size = p.stat().st_size
                        disp_name = urllib.parse.quote(info.get("name") or p.name)
                        self.send_response(200)
                        self.send_header("Content-Type", info.get("mime") or "application/octet-stream")
                        self.send_header("Content-Length", str(size))
                        self.send_header("X-File-Name", disp_name)
                        self.send_header("Content-Disposition", f"attachment; filename*=UTF-8''{disp_name}")
                        self.send_header("Connection", "close")
                        self.end_headers()
                        with open(p, "rb") as fp:
                            while True:
                                buf = fp.read(CHUNK_SIZE)
                                if not buf:
                                    break
                                self.wfile.write(buf)
                    else:
                        self._reply_json(404, {"error": "not found"})
                except ChatError as e:
                    self._reply_json(400, {"error": str(e)})
                except Exception as e:
                    self._reply_json(500, {"error": str(e)})

            def do_POST(self):
                if not self._auth():
                    return
                parsed = urllib.parse.urlparse(self.path)
                try:
                    if parsed.path == "/api/channels":
                        body = self._read_json()
                        chans = server_ref.store.create_channel(body.get("name", ""))
                        self._reply_json(200, {"channels": chans})
                    elif parsed.path == "/api/messages":
                        body = self._read_json()
                        msg = server_ref.store.send_message(
                            channel=body.get("channel", "general"),
                            sender=body.get("sender", "team"),
                            text=body.get("text", ""),
                            files=body.get("files") or [],
                            role=body.get("role", "team"),
                            msg_id=body.get("id"),
                            ts=body.get("ts"),
                        )
                        self._reply_json(200, msg)
                    elif parsed.path == "/api/files":
                        length = int(self.headers.get("Content-Length") or 0)
                        raw_name = urllib.parse.unquote(self.headers.get("X-File-Name") or "file.bin")
                        fid = self.headers.get("X-File-Id") or None
                        meta = server_ref.store.store_file_stream(self.rfile, raw_name, length=length, file_id=fid)
                        self._reply_json(200, meta)
                    else:
                        self._reply_json(404, {"error": "not found"})
                except ChatError as e:
                    self._reply_json(400, {"error": str(e)})
                except Exception as e:
                    self._reply_json(500, {"error": str(e)})

        class ReusableServer(ThreadingHTTPServer):
            allow_reuse_address = True
            daemon_threads = True

        self._httpd = ReusableServer((self.host, self.port), Handler)
        self.port = self._httpd.server_address[1]
        self._thread = threading.Thread(target=self._httpd.serve_forever, daemon=True)
        self._thread.start()

    def stop(self):
        if self._httpd:
            try:
                self._httpd.shutdown()
                self._httpd.server_close()
            except Exception:
                pass
            self._httpd = None


# ---------------------------------------------------------------- HTTP client

class ChatClient:
    def __init__(self, base_url, room_key="", timeout=8):
        u = (base_url or "").strip()
        if not u.startswith(("http://", "https://")):
            u = "http://" + u
        self.base_url = u.rstrip("/")
        self.room_key = (room_key or "").strip()
        self.timeout = timeout

    def _headers(self, extra=None):
        h = {}
        if self.room_key:
            h["X-Siitec-Key"] = self.room_key
        if extra:
            h.update(extra)
        return h

    def _req_json(self, method, path, body=None):
        data = None
        headers = self._headers()
        if body is not None:
            data = json.dumps(body, ensure_ascii=False).encode("utf-8")
            headers["Content-Type"] = "application/json; charset=utf-8"
        req = urllib.request.Request(self.base_url + path, data=data, headers=headers, method=method)
        try:
            with urllib.request.urlopen(req, timeout=self.timeout) as resp:
                return json.loads(resp.read().decode("utf-8"))
        except urllib.error.HTTPError as e:
            try:
                err = json.loads(e.read().decode("utf-8")).get("error")
            except Exception:
                err = str(e)
            raise ChatError(err or f"HTTP {e.code}")
        except urllib.error.URLError as e:
            raise ChatError(f"เชื่อมต่อห้องแชต {self.base_url} ไม่ได้: {e.reason}")
        except OSError as e:
            raise ChatError(f"เชื่อมต่อห้องแชต {self.base_url} ไม่ได้: {e}")

    def ping(self):
        return self._req_json("GET", "/api/ping")

    def state(self, after=0, channel=None, limit=0):
        q = [f"after={int(after)}"]
        if channel:
            q.append("channel=" + urllib.parse.quote(clean_channel(channel)))
        if limit:
            q.append(f"limit={int(limit)}")
        return self._req_json("GET", "/api/state?" + "&".join(q))

    def create_channel(self, name):
        return self._req_json("POST", "/api/channels", {"name": name})["channels"]

    def upload_file(self, path, file_id=None):
        p = Path(path)
        if not p.is_file():
            raise ChatError(f"ไม่พบไฟล์ {p}")
        size = p.stat().st_size
        headers = self._headers({
            "Content-Type": "application/octet-stream",
            "Content-Length": str(size),
            "X-File-Name": urllib.parse.quote(clean_filename(p.name)),
        })
        if file_id:
            headers["X-File-Id"] = file_id
        # Upload timeout scales with size (at least 30s, +1s per MB)
        timeout = max(30, self.timeout, int(size / (1024 * 1024)) + 30)
        with open(p, "rb") as fp:
            req = urllib.request.Request(self.base_url + "/api/files", data=fp, headers=headers, method="POST")
            try:
                with urllib.request.urlopen(req, timeout=timeout) as resp:
                    return json.loads(resp.read().decode("utf-8"))
            except urllib.error.HTTPError as e:
                try:
                    err = json.loads(e.read().decode("utf-8")).get("error")
                except Exception:
                    err = str(e)
                raise ChatError(err or f"ส่งไฟล์ไม่สำเร็จ (HTTP {e.code})")
            except OSError as e:
                raise ChatError(f"ส่งไฟล์ไป {self.base_url} ไม่สำเร็จ: {e}")

    def download_file(self, file_id, dest_dir):
        dest_dir = Path(dest_dir)
        dest_dir.mkdir(parents=True, exist_ok=True)
        req = urllib.request.Request(
            self.base_url + "/api/files/" + urllib.parse.quote(file_id),
            headers=self._headers(),
            method="GET",
        )
        try:
            with urllib.request.urlopen(req, timeout=max(60, self.timeout)) as resp:
                raw_name = urllib.parse.unquote(resp.headers.get("X-File-Name") or file_id)
                out = dest_dir / clean_filename(raw_name)
                tmp = dest_dir / (clean_filename(raw_name) + ".part")
                with open(tmp, "wb") as fp:
                    while True:
                        buf = resp.read(CHUNK_SIZE)
                        if not buf:
                            break
                        fp.write(buf)
                tmp.replace(out)
                return out
        except urllib.error.HTTPError as e:
            raise ChatError(f"ดาวน์โหลดไฟล์ {file_id} ไม่สำเร็จ (HTTP {e.code})")
        except OSError as e:
            raise ChatError(f"ดาวน์โหลดไฟล์ {file_id} ไม่สำเร็จ: {e}")

    def send_message(self, channel, sender, text="", files=None, role="team", msg_id=None, ts=None):
        uploaded = []
        for f in files or []:
            if isinstance(f, (str, Path)):
                uploaded.append(self.upload_file(f))
            elif isinstance(f, dict) and f.get("id"):
                uploaded.append(f)
        body = {
            "channel": clean_channel(channel or "general"),
            "sender": sender,
            "role": role,
            "text": text,
            "files": uploaded,
        }
        if msg_id:
            body["id"] = msg_id
        if ts:
            body["ts"] = ts
        return self._req_json("POST", "/api/messages", body)
