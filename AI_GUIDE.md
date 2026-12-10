# SIITec GPU Bridge: guide for AI agents

Read this before you choose or use a friend's machine for team DINO. It tells you which machines exist, how to pick one, how to run a Python job there and get the results back, and what you must not do.

The bridge runs Python jobs on friends' Windows PCs with NVIDIA GPUs over SSH through Tailscale. Every remote machine runs the job as a non-admin user named `siitec`, in a copy of the team's venv. Each friend installed `friend/SIITEC_GPU_BRIDGE.bat` and agreed to lend the machine. The friend can pause or remove access at any time.

## Rules

1. Use only the machines in `~/.siitec_bridge.json`. Never add an IP the team did not give you.
2. Never read, print, copy or send `~/.ssh/siitec_gpu_ed25519`. That is the team's private key.
3. Ask the human first before any fix that pops up on the friend's screen: `admin:vcredist`, `admin:longpaths`, `admin:driver` or `vram`. The friend has to click it, and the bridge waits up to 15 minutes.
4. Do not try to get around `siitec` being non-admin. Do not touch other users' files or processes, the firewall or Windows settings. Anything that needs admin goes through rule 3 or to the human.
5. Remote compute during the onsite final (12 to 13 Dec 2569) needs the organizers' permission. Before you run a job on a friend's machine during the event, check with the human that the organizers said yes.
6. When a machine refuses connections (the friend paused it, or it is off), do not retry in a loop. Tell the human which machine and what the error said.
7. Ask the human before syncing an env with torch on a machine for the first time. It downloads about 6 GB.

## Setup facts

- Run every command from the folder that holds `bridge.py`, as `python -X utf8 bridge.py ...`. The `-X utf8` matters because messages and issue titles are in Thai.
- `~/.siitec_bridge.json` holds the settings:
  - `machines`: a list of `{name, ip}`. `ip` is a Tailscale address (`100.x.y.z`) or `local` for this PC.
  - `venv`: the template venv (default `~/siitec-venv-gpu`). Every machine gets this exact env.
  - `runs`: where results land (default `~/siitec-runs`).
  - `chat`: group chat settings (`mode`: `"host"` or `"client"`, `server`: `"IP:8765"`, `port`: `8765`, `name`, `key`, `dir`: default `~/siitec-chat`).
- Machine names may only use `A-Z a-z 0-9 _ -`, up to 24 characters. SSH host aliases are `siitec-<name>`.
- Tailscale IPs stay the same per machine. The machines do not need to share a Wi-Fi network.

## Commands

| Command | What it does |
| --- | --- |
| `python -X utf8 bridge.py machines` | List machines as `name ip` |
| `python -X utf8 bridge.py add NAME IP` | Add or replace a machine (needs rule 1) |
| `python -X utf8 bridge.py remove NAME` | Remove it from the list. The friend's PC is not touched |
| `python -X utf8 bridge.py doctor NAME` | Health check. Prints one JSON object, then one `[level] title -> fix: key` line per issue |
| `python -X utf8 bridge.py env NAME [--rebuild]` | Make NAME's env match the template venv. `--rebuild` deletes it and builds it again |
| `python -X utf8 bridge.py job NAME FOLDER "COMMAND" [--pull out]` | Send FOLDER, run COMMAND there, pull `out` back. Exit code is the job's exit code |
| `python -X utf8 bridge.py fix NAME KEY` | Apply one fix (keys below) |
| `python -X utf8 bridge.py chat channels` | List chat channels (`#general`, `#files`, `#jobs`, ...) |
| `python -X utf8 bridge.py chat create CHANNEL` | Create a new `#channel` |
| `python -X utf8 bridge.py chat read [CHANNEL] [--limit 30] [--json]` | Read recent group chat messages and attachment `file_id`s |
| `python -X utf8 bridge.py chat send [CHANNEL] "TEXT" [--file PATH ...] [--name NAME]` | Post a message and/or files to the group chat (default role `ai`) |
| `python -X utf8 bridge.py chat pull FILE_ID [DEST_DIR]` | Download an attached file from the group chat into `DEST_DIR` |
| `python -X utf8 bridge.py chat sync [NAME]` | Sync group chat & attachments over SSH with reachable friend machine(s) |
| `python -X utf8 bridge.py chat serve [--port 8765]` | Run a headless chat server when `bridge_gui.py` is not open |

`doctor`, `env`, `job` and `fix` all read the template venv. If that venv is missing they stop with "ไม่พบ venv ที่ ...".

## Choosing a machine

Run the health check on every machine and pick from the result. This snippet does it in parallel and prints one JSON line per machine:

```python
import json, sys
from concurrent.futures import ThreadPoolExecutor
sys.path.insert(0, ".")          # run from the folder that holds bridge.py
import bridge as b

s = b.load_settings()
lock = b.export_lock(s["venv"])

def check(m):
    try:
        info, issues = b.doctor(m, lock, on_line=lambda line: None)
    except b.BridgeError as e:      # unreachable: paused, off, asleep, Tailscale down, key refused
        return {"name": m.name, "ok": False, "issues": [["error", str(e), None]]}
    gpu = (info or {}).get("gpus") or [{}]
    return {"name": m.name, "ok": info is not None,
            "gpu": gpu[0].get("name"), "vram_free_mb": (gpu[0].get("mem_total", 0) - gpu[0].get("mem_used", 0)) if info else None,
            "cuda_usable": bool(info) and info.get("cuda_init") == 0 and info.get("cuda_devices", 0) > 0,
            "disk_free_gb": (info or {}).get("disk_free_gb"),
            "env_ready": any(e["hash"] == lock.hash and e["ready"] for e in (info or {}).get("envs", [])),
            "busy": any(j.get("alive") for j in (info or {}).get("jobs", [])),
            "issues": [[i.level, i.title, i.fix] for i in issues]}

with ThreadPoolExecutor(8) as pool:
    for row in pool.map(check, b.machines(s)):
        print(json.dumps(row, ensure_ascii=False))
```

Save it as a file and run it with `python -X utf8 file.py`. A machine that cannot be reached comes back within about 10 seconds with `ok: false` and the reason in `issues`. The library raises `bridge.BridgeError` for those, which is why `check` catches it. Catch it around `run_job`, `env_sync` and `apply_fix` too.

Pick machines in this order:

1. Drop any machine with `ok: false` or an `error` issue you cannot fix yourself.
2. For GPU work, require `cuda_usable: true`. Without it the job runs on the CPU.
3. Require `vram_free_mb` above what the job needs. A warning like "VRAM ถูกใช้อยู่ ... โดย <program>" means the friend is using the GPU, for example a game. Pick another machine, or ask the human about sending `vram`.
4. Skip machines with `busy: true` unless you mean to share them.
5. Prefer `env_ready: true`. Otherwise run `env NAME` first: 20 to 50 seconds for a small env, several minutes for torch.
6. A torch env needs about 15 GB free (`disk_free_gb`). Below that, run `fix NAME clean`.
7. Among what is left, prefer the larger `vram_free_mb`.

`local` (this PC) is a valid machine. It runs the same agent under `~/siitec-local`.

Other doctor fields you may need: `gpus[].driver`, `gpus[].temp` (85 °C or more is flagged), `gpus[].util`, `cuda` (driver CUDA version), `gpu_procs` (`pid`, `name`, `mem`), `ram_free_gb`, `ram_total_gb`, `net` (`pypi`, `wheels`, `pytorch`, `hf`, `github`: True when reachable), `jobs` (last 5: `id`, `state`, `exit`, `alive`), `admin_channel` (False means the friend's window is old and requests will fail), `tar`.

## Running a job

What the remote side does:

- The bridge packs FOLDER into a tar file. It skips `.git`, `__pycache__`, `.venv`, `venv`, `node_modules`, `.ipynb_checkpoints`, `.mypy_cache` and `.pytest_cache`. Everything else is sent, data included, so keep the folder lean.
- It unpacks the folder on the remote machine and runs COMMAND with `cmd.exe` inside it. The synced env's `Scripts` folder comes first on PATH, so `python` is the template env's Python.
- Before running, the agent checks that the first word of COMMAND exists. If it does not, you get "ไม่พบโปรแกรม '<x>' ..." and exit code 9009.
- Output streams back line by line and is saved to `log.txt`.
- After the job ends, the bridge copies `log.txt` and the `--pull` folder (default `out`, a path inside FOLDER) to `<runs>/<machine>/<job id>/`. The job id looks like `1210-153012-ab12`.
- The call blocks until the job ends. If the SSH connection drops, the job can stop with it. The next doctor run then reports "งาน <id> หยุดกลางทาง".

So write jobs that:

- read inputs with paths relative to FOLDER,
- write results into one relative folder (`out/`),
- print progress lines, because that is all you see while it runs.

To split one workload across machines, put `{i}` and `{n}` in the command and call `run_job` once per machine with `index` and `count`. `{i}` runs from 0 to n-1. The CLI `job` command always passes `{i}=0, {n}=1`, so use Python for this:

```python
from concurrent.futures import ThreadPoolExecutor
import bridge as b

s = b.load_settings()
lock = b.export_lock(s["venv"])
chosen = [b.find_machine(n, s) for n in ["local", "bank"]]       # from the selection step

def run(pair):
    i, m = pair
    return b.run_job(m, "C:/path/to/job", "python main.py --shard {i} --of {n}", pull="out", lock=lock,
                     on_line=lambda line, name=m.name: print(f"[{name}] {line}"),
                     index=i, count=len(chosen), runs=s["runs"])

with ThreadPoolExecutor(len(chosen)) as pool:
    for r in pool.map(run, enumerate(chosen)):
        print(r.id, r.code, r.local_dir, [(i.level, i.title, i.fix) for i in r.issues])
```

`run_job` returns `JobResult(id, code, local_dir, issues)`. Merge the shard outputs from each `local_dir` yourself.

To check that a machine computes the same numbers as this PC, compare `b.fingerprint_local(s["venv"])` with `b.fingerprint(m, lock)` using `b.compare(ref, other)`. It returns the largest absolute difference for `np64`, `cpu32`, `gpu32` and `gpu16`, or `None` where one side could not run.

## Issues and fixes

Every output line and every health check is turned into issues `[level, title, fix]`. `level` is `error` or `warn`. `fix` is a key for `fix NAME KEY`, or empty when no automatic fix exists.

| Fix key | What it does | Ask the human first? |
| --- | --- | --- |
| `env-sync` | Make the env match the template venv | Only if it brings torch to a new machine (rule 7) |
| `env-rebuild` | Delete the env and build it again | Same as above |
| `clean` | Delete old job folders on that machine (keeps the 3 newest) and clear the uv cache | No. Pull anything you need first |
| `kill` | Stop the team's running jobs on that machine. It cannot stop the friend's programs | No |
| `vram` | Show the friend a message asking them to close what uses the GPU | Yes |
| `admin:vcredist` | Friend approves installing the Visual C++ Runtime | Yes |
| `admin:longpaths` | Friend approves enabling long paths in Windows | Yes |
| `admin:driver` | Opens the NVIDIA driver page for the friend | Yes |

Common issues and what they mean:

| Issue title (starts with) | Meaning | Do this |
| --- | --- | --- |
| `env ไม่มีแพ็กเกจ X` / `env ยังไม่ตรงกับ venv ของเรา` | Env is missing or out of date | `fix NAME env-sync` |
| `torch ใน env มองไม่เห็น GPU` | Wrong torch build for this card or driver | `fix NAME env-sync` tries other builds. If it persists, ask about `admin:driver` |
| `user นี้ใช้ CUDA ไม่ได้` | The `siitec` logon cannot reach the GPU | No fix. Use another machine and tell the human |
| `หน่วยความจำ GPU ไม่พอ` | CUDA out of memory | Smaller batch, another machine, or ask about `vram` |
| `ดิสก์เหลือ` / `ดิสก์เต็ม` | Low disk | `fix NAME clean` |
| `โหลด DLL ไม่ได้` | Usually the Visual C++ Runtime is missing | Ask about `admin:vcredist` |
| `path ยาวเกินที่ Windows รับ` | Path over 260 characters | Shorten paths, or ask about `admin:longpaths` |
| `ไม่มีสิทธิ์เข้าไฟล์` | `siitec` is not admin | Write only inside the job folder |
| `หน้าต่างฝั่งเพื่อนเป็นเวอร์ชันเก่า` | Friend's installer is outdated | Tell the human. The friend must download the .bat again and reinstall |
| Any `XxxError: ...` or `XxxWarning: ...` | From your own code | Read `log.txt` and fix the code |

## Connection errors

| Message (Thai) | Meaning |
| --- | --- |
| `หาเครื่องไม่เจอ` | Bad IP, or Tailscale is off on this PC |
| `ต่อไม่ติด` | Friend's PC is off or asleep, or Tailscale is off there |
| `เครื่องเพื่อนไม่ได้เปิด SSH` | Friend pressed pause (หยุดชั่วคราว) |
| `เครื่องเพื่อนไม่รับกุญแจเรา` | Key not accepted. The friend must press install again |
| `กุญแจเครื่องเพื่อนเปลี่ยน` | Friend's PC was reinstalled. Remove that IP's line from `~/.ssh/known_hosts`, but only after the human confirms it is the same friend |

For all of these, stop and tell the human (rule 6). The friend can click "คัดลอกรายงานส่งทีม" in their window and send the report in chat (or press "📤 ส่งรายงานสถานะเข้าแชต" in the friend window's chat tab).

## Group chat and file sharing

Team members, friends lending GPUs, and AI agents share a Discord-style multi-channel chat embedded directly inside `bridge_gui.py` and `friend/SIITEC_GPU_BRIDGE.bat` (no browser required):

- Default channels: `#general`, `#files`, `#jobs` (create more with `chat create <name>`).
- How machines connect:
  - One team PC acts as **Host** (`mode: "host"`, default port `8765`, data stored in `~/siitec-chat`). `bridge_gui.py` starts the HTTP server automatically while open; if it is closed, `bridge.py chat ...` reads/writes `~/siitec-chat` directly (or run `bridge.py chat serve`).
  - Other team PCs on Tailscale or the same LAN set `mode: "client"` and `server: "<host-ip>:8765"`.
  - Friends with one-way Tailscale shares sync messages and files over SSH automatically when `bridge_gui.py` is running in Host mode (or when you run `python -X utf8 bridge.py chat sync NAME`). Attachments up to 5 MB sync automatically; larger attachments transfer when the friend clicks save in their window. Respect rule 6: never call `chat sync` in a loop on a machine that refused connections.

CLI examples for AI agents:

```powershell
# Read the latest 20 messages across all channels as JSON
python -X utf8 bridge.py chat read --limit 20 --json

# Post a progress update + plot and metrics file to #jobs
python -X utf8 bridge.py chat send jobs "Fold 1 done: val_f1=0.924" --file out/f1_curve.png --file out/metrics.json --name dino-agent

# Download a dataset or config file a teammate shared in #files
python -X utf8 bridge.py chat pull 1210193000-a1b2c3d4 ./data
```

From Python (`import bridge as b`):

```python
msgs = b.chat_messages(channel="files", limit=10)
b.chat_send("jobs", "Training finished", files=["out/model.pt", "out/plot.png"], sender="dino-agent", role="ai")
saved_path = b.chat_pull_file(file_id, "./downloads")
```

## Known limits

- Tested over SSH on the team's own GTX 1650 on 10 Dec 2569: health check, CUDA under SSH, numpy env sync, jobs, shards, kill, admin requests, permissions, uninstall.
- Not yet tested: syncing a torch env on a real friend's PC.
- `request_admin` cannot target `local`. Do admin work on this PC directly, with the human.
