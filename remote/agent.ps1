# SIITec GPU Bridge agent: the one script the team runs on a machine (as user 'siitec' over SSH, or locally).
# Everything it creates or deletes lives under -Root, uv's Python, cache and tools included.
#   doctor                         health as one '@@JSON {...}' line
#   prep -Id JOB                   make jobs\JOB for the bundle upload
#   env-sync -Id HASH -Arg PYVER   build envs\HASH from locks\HASH.txt (+ locks\HASH.torch.txt), uv only
#   env-remove -Id HASH            delete envs\HASH
#   job -Id JOB -EnvId HASH -Cmd64 B64   unpack jobs\JOB\bundle.tgz, run the command in the env, stream and log it
#   job-status -Id JOB             status.json and the log tail, for reattaching
#   kill [-Id JOB]                 stop the process trees this agent started (all running jobs without -Id)
#   clean [-Arg KEEP]              delete finished jobs except the newest KEEP (default 3) and uv's cache
#   fingerprint -EnvId HASH          run bin\fingerprint.py in the env
#   request -Id REQ -Arg FIX[:TEXT]    ask the friend's window to run a whitelisted admin fix (or show TEXT)
#   request-result -Id REQ         the friend's answer, if any
#   chat-poll [-Arg AFTER_ID]      read friend's outgoing chat messages/file requests and report inbox state
#   chat-apply                     apply chat\stage_in\push.tgz from team into friend's chat inbox
param(
    [Parameter(Mandatory = $true)][string]$Action,
    [string]$Root = (Join-Path $HOME 'siitec'),
    [string]$Id = '',
    [string]$EnvId = 'none',
    [string]$Cmd64 = '',
    [string]$Arg = '',
    [string]$Text64 = ''   # free text travels base64: the remote login shell is cmd.exe, which splits on spaces
)
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$Utf8 = New-Object Text.UTF8Encoding $false
[Console]::OutputEncoding = $Utf8
$Inbox = Join-Path $env:ProgramData 'siitec-bridge\inbox'
$Results = Join-Path $env:ProgramData 'siitec-bridge\results'
$LocalMode = (Split-Path $Root -Leaf) -eq 'siitec-local'
$ChatBase = $(if ($LocalMode) { Join-Path $Root 'friend-chat' } else { Join-Path $env:ProgramData 'siitec-bridge\chat' })
$ChatInbox = Join-Path $ChatBase 'inbox'
$ChatOutbox = Join-Path $ChatBase 'outbox'

foreach ($d in 'bin', 'envs', 'jobs', 'locks', 'uv', 'chat') { New-Item -ItemType Directory -Force (Join-Path $Root $d) | Out-Null }
$env:UV_PYTHON_INSTALL_DIR = Join-Path $Root 'uv\python'
$env:UV_CACHE_DIR = Join-Path $Root 'uv\cache'
$env:UV_TOOL_DIR = Join-Path $Root 'uv\tools'
$env:UV_PYTHON_PREFERENCE = 'only-managed'
$env:UV_NO_PROGRESS = '1'
$env:PYTHONUNBUFFERED = '1'
$env:PYTHONIOENCODING = 'utf-8'
$Uv = Join-Path $Root 'bin\uv.exe'
$Tar = Join-Path $env:windir 'System32\tar.exe'   # Windows' bsdtar, never a Git or MSYS tar that happens to be on PATH

function Out-Line([string]$s) { [Console]::Out.WriteLine($s); [Console]::Out.Flush() }

# runs a command line through cmd with stderr merged, streams every line, optionally logs it and records the PID
function Invoke-Streamed([string]$CommandLine, [string]$WorkDir = '', [string]$LogFile = '', [string]$PidFile = '') {
    $psi = New-Object Diagnostics.ProcessStartInfo
    $psi.FileName = Join-Path $env:windir 'System32\cmd.exe'
    # chcp 65001 so cmd's own messages arrive as UTF-8 like everything else (Thai Windows would send them in the OEM codepage)
    $psi.Arguments = '/d /s /c "chcp 65001 >nul & ' + $CommandLine + ' 2>&1"'
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.StandardOutputEncoding = $Utf8
    $psi.CreateNoWindow = $true
    if ($WorkDir) { $psi.WorkingDirectory = $WorkDir }
    $p = [Diagnostics.Process]::Start($psi)
    if ($PidFile) { [IO.File]::WriteAllText($PidFile, "$($p.Id)") }
    $log = $null
    if ($LogFile) { $log = New-Object IO.StreamWriter($LogFile, $true, $Utf8); $log.AutoFlush = $true }
    while ($null -ne ($line = $p.StandardOutput.ReadLine())) {
        Out-Line $line
        if ($log) { $log.WriteLine($line) }
    }
    $p.WaitForExit()
    if ($log) { $log.Close() }
    $p.ExitCode
}

function Read-Json($path) { if (Test-Path $path) { [IO.File]::ReadAllText($path, $Utf8) | ConvertFrom-Json } }
function Write-Json($path, $obj) { [IO.File]::WriteAllText($path, ($obj | ConvertTo-Json -Compress -Depth 5), $Utf8) }

function Test-Alive($pidFile) {
    if (-not (Test-Path $pidFile)) { return $false }
    $p = Get-Process -Id ([int][IO.File]::ReadAllText($pidFile)) -ErrorAction SilentlyContinue
    [bool]$p
}

function Install-Uv {
    if (Test-Path $Uv) { return }
    Out-Line 'downloading uv...'
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
    $zip = Join-Path $Root 'bin\uv.zip'
    Invoke-WebRequest -UseBasicParsing 'https://github.com/astral-sh/uv/releases/latest/download/uv-x86_64-pc-windows-msvc.zip' -OutFile $zip
    Expand-Archive $zip (Join-Path $Root 'bin') -Force
    Remove-Item $zip
}

function Test-Port([string]$h) {
    $c = New-Object Net.Sockets.TcpClient
    try { $c.ConnectAsync($h, 443).Wait(3000) -and $c.Connected } catch { $false } finally { $c.Dispose() }
}

function Get-Doctor {
    $info = [ordered]@{ agent = 2; root = $Root; user = $env:USERNAME; host = $env:COMPUTERNAME }
    $smi = Get-Command nvidia-smi -ErrorAction SilentlyContinue
    $gpus = @(); $procs = @(); $cuda = $null
    if ($smi) {
        $q = & $smi.Source --query-gpu=name,driver_version,memory.total,memory.used,temperature.gpu,utilization.gpu --format=csv,noheader,nounits 2>$null
        foreach ($l in @($q)) {
            $f = $l -split ',\s*'
            if ($f.Count -ge 6) { $gpus += [ordered]@{ name = $f[0]; driver = $f[1]; mem_total = [int]$f[2]; mem_used = [int]$f[3]; temp = [int]$f[4]; util = [int]$f[5] } }
        }
        foreach ($l in @(& $smi.Source --query-compute-apps=pid,process_name,used_memory --format=csv,noheader,nounits 2>$null)) {
            $f = $l -split ',\s*'
            if ($f.Count -ge 3) { $procs += [ordered]@{ pid = $f[0]; name = (Split-Path $f[1] -Leaf); mem = $f[2] } }
        }
        $head = (& $smi.Source 2>$null) -join "`n"
        if ($head -match 'CUDA (?:UMD )?Version:\s*([\d.]+)') { $cuda = $Matches[1] }
    }
    $info.gpus = $gpus; $info.gpu_procs = $procs; $info.cuda = $cuda
    # Get-PSDrive leaves Free empty for some logons; DriveInfo asks the volume directly
    $drive = New-Object IO.DriveInfo ((Resolve-Path $Root).Path.Substring(0, 1))
    $info.disk_free_gb = [math]::Round($drive.AvailableFreeSpace / 1GB, 1)
    # not WMI: over SSH 'siitec' has a network logon, and WMI refuses non-admin network logons
    Add-Type -AssemblyName Microsoft.VisualBasic
    $ci = New-Object Microsoft.VisualBasic.Devices.ComputerInfo
    $info.ram_total_gb = [math]::Round($ci.TotalPhysicalMemory / 1GB, 1)
    $info.ram_free_gb = [math]::Round($ci.AvailablePhysicalMemory / 1GB, 1)
    $info.uv = Test-Path $Uv
    $envs = @()
    foreach ($d in Get-ChildItem (Join-Path $Root 'envs') -Directory) {
        $r = Read-Json (Join-Path $d.FullName '.siitec-ready.json')
        $envs += [ordered]@{ hash = $d.Name; ready = [bool]$r; cuda = $(if ($r) { $r.cuda } else { $false }); torch = $(if ($r) { $r.torch } else { '' }) }
    }
    $info.envs = $envs
    $jobs = @()
    foreach ($d in Get-ChildItem (Join-Path $Root 'jobs') -Directory | Sort-Object LastWriteTime -Descending | Select-Object -First 5) {
        $s = Read-Json (Join-Path $d.FullName 'status.json')
        if ($s) { $jobs += [ordered]@{ id = $d.Name; state = $s.state; exit = $s.exit; alive = (Test-Alive (Join-Path $d.FullName 'pid.txt')) } }
    }
    $info.jobs = $jobs
    $info.net = [ordered]@{ pypi = (Test-Port 'pypi.org'); wheels = (Test-Port 'files.pythonhosted.org'); pytorch = (Test-Port 'download.pytorch.org'); hf = (Test-Port 'huggingface.co'); github = (Test-Port 'github.com') }
    $info.admin_channel = (Test-Path $Inbox)
    $info.chat_channel = (Test-Path $ChatInbox)
    $info.tar = Test-Path $Tar
    # can this logon (over SSH: a service session, not the desktop) reach the GPU at all? asked of the driver directly,
    # so it is known before any torch download
    $info.cuda_init = $null; $info.cuda_devices = 0
    if ($gpus.Count) {
        try {
            if (-not ('SiitecAgent.Cuda' -as [type])) {
                Add-Type -Namespace SiitecAgent -Name Cuda -MemberDefinition '[DllImport("nvcuda.dll")] public static extern int cuInit(uint flags); [DllImport("nvcuda.dll")] public static extern int cuDeviceGetCount(out int count);'
            }
            $info.cuda_init = [SiitecAgent.Cuda]::cuInit(0)
            $n = 0
            if ($info.cuda_init -eq 0) { [void][SiitecAgent.Cuda]::cuDeviceGetCount([ref]$n) }
            $info.cuda_devices = $n
        } catch { $info.cuda_init = -1 }
    }
    $info
}

function Sync-Env {
    $lock = Join-Path $Root "locks\$Id.txt"
    $torchFile = Join-Path $Root "locks\$Id.torch.txt"
    if (-not (Test-Path $lock)) { throw "no lock file $lock" }
    $envDir = Join-Path $Root "envs\$Id"
    $py = Join-Path $envDir 'Scripts\python.exe'
    Install-Uv
    if (-not (Test-Path $py)) {
        Out-Line "Python $Arg ..."
        $code = Invoke-Streamed "`"$Uv`" python install $Arg"
        # uv then links cpython-3.13 -> cpython-3.13.7; under sshd Windows refuses links a non-admin made (os error 448).
        # The interpreter itself is fine, so use its real folder and never the link
        $base = Get-ChildItem $env:UV_PYTHON_INSTALL_DIR -Directory -Filter "cpython-$Arg-*" -ErrorAction SilentlyContinue |
            Where-Object { -not ($_.Attributes -band [IO.FileAttributes]::ReparsePoint) } |
            ForEach-Object { Join-Path $_.FullName 'python.exe' } | Where-Object { Test-Path $_ } | Select-Object -First 1
        if (-not $base) { throw "uv could not install Python $Arg (exit $code)" }
        if ($code -ne 0) { Out-Line "(the error above is only uv's version link; Python $Arg is installed and used directly)" }
        # drop the links (rmdir removes a link, never what it points to) so the venv records the real folder
        Get-ChildItem $env:UV_PYTHON_INSTALL_DIR -Directory -ErrorAction SilentlyContinue |
            Where-Object { $_.Attributes -band [IO.FileAttributes]::ReparsePoint } |
            ForEach-Object { cmd /d /c "rmdir `"$($_.FullName)`"" | Out-Null }
        if ((Invoke-Streamed "`"$Uv`" venv `"$envDir`" --python `"$base`"") -ne 0) { throw 'uv venv failed' }
        $cfg = Join-Path $envDir 'pyvenv.cfg'
        $home_ = Split-Path $base
        [IO.File]::WriteAllText($cfg, (((Get-Content $cfg) | ForEach-Object { if ($_ -like 'home = *') { "home = $home_" } else { $_ } }) -join "`r`n") + "`r`n")
    }
    Out-Line 'packages ...'
    if ((Invoke-Streamed "`"$Uv`" pip install --python `"$py`" -r `"$lock`"") -ne 0) { throw 'package install failed' }
    $torch = ''; $cudaOk = $false
    if (Test-Path $torchFile) {
        $lines = @(Get-Content $torchFile | Where-Object { $_ -and -not $_.StartsWith('#') })
        $want = ((Get-Content $torchFile | Where-Object { $_ -like '#backend=*' }) -replace '#backend=', '')
        $specs = $lines -join ' '
        $reinstall = ($lines | ForEach-Object { '--reinstall-package ' + ($_ -split '==')[0] }) -join ' '
        if ($want -eq 'cpu') { $tries = @('cpu') } else { $tries = @($want, 'auto', 'cu128', 'cu126', 'cu124', 'cu121', 'cu118') | Where-Object { $_ } | Select-Object -Unique }
        foreach ($b in $tries) {
            Out-Line "torch ($b) ..."
            if ((Invoke-Streamed "`"$Uv`" pip install --python `"$py`" --torch-backend $b $reinstall $specs") -ne 0) { continue }
            $torch = $b
            if ($want -eq 'cpu') { break }
            if ((Invoke-Streamed "`"$py`" -c `"import torch,sys; ok=torch.cuda.is_available(); print('torch', torch.__version__, 'cuda', ok); sys.exit(0 if ok else 3)`"") -eq 0) { $cudaOk = $true; break }
            Out-Line "torch build $b does not see the GPU here, trying the next one"
        }
        if (-not $torch) { throw 'no torch build would install' }
    }
    Write-Json (Join-Path $envDir '.siitec-ready.json') ([ordered]@{ python = $Arg; torch = $torch; cuda = $cudaOk; at = (Get-Date).ToString('s') })
    Out-Line "env $Id ready (torch: $torch, cuda: $cudaOk)"
}

function Start-Job2 {
    $jd = Join-Path $Root "jobs\$Id"
    $work = Join-Path $jd 'work'
    $bundle = Join-Path $jd 'bundle.tgz'
    if (Test-Path $bundle) {
        New-Item -ItemType Directory -Force $work | Out-Null
        if ((Invoke-Streamed "`"$Tar`" -xzf `"$bundle`" -C `"$work`"") -ne 0) { throw 'could not unpack the job bundle' }
        Remove-Item $bundle
    }
    if (-not (Test-Path $work)) { throw "job $Id has no files" }
    if ($EnvId -ne 'none') {
        $envDir = Join-Path $Root "envs\$EnvId"
        if (-not (Test-Path (Join-Path $envDir '.siitec-ready.json'))) { Out-Line "@@ENV-MISSING $EnvId"; exit 2 }
        $env:VIRTUAL_ENV = $envDir
        $env:PATH = (Join-Path $envDir 'Scripts') + ';' + $env:PATH
    }
    $cmd = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($Cmd64))
    # cmd's "not recognized" is localized and its exit code varies, so check the program before starting it
    $first = ($cmd.Trim() -split '\s+', 2)[0].Trim('"')
    $builtin = 'cd', 'chdir', 'set', 'echo', 'call', 'if', 'for', 'pushd', 'popd', 'dir', 'copy', 'type', 'start', 'mkdir', 'md', 'del', 'move', 'ren', 'cls', 'exit'
    if ($builtin -notcontains $first.ToLower() -and -not (Test-Path (Join-Path $work $first)) -and -not (Get-Command $first -ErrorAction SilentlyContinue)) {
        Out-Line "@@NOTFOUND $first"
        exit 9009
    }
    $status = Join-Path $jd 'status.json'
    Write-Json $status ([ordered]@{ id = $Id; cmd = $cmd; env = $EnvId; state = 'running'; started = (Get-Date).ToString('s') })
    $code = Invoke-Streamed $cmd $work (Join-Path $jd 'log.txt') (Join-Path $jd 'pid.txt')
    $s = Read-Json $status
    $state = $(if ($s.state -eq 'killed') { 'killed' } elseif ($code -eq 0) { 'ok' } else { 'failed' })
    Write-Json $status ([ordered]@{ id = $Id; cmd = $cmd; env = $EnvId; state = $state; exit = $code; started = $s.started; ended = (Get-Date).ToString('s') })
    if ($state -eq 'killed') { Out-Line '@@KILLED' }
    Out-Line "@@EXIT $code"
    exit $code
}

# the process and everything it started. Not taskkill /T: under SSH it answers "Access denied" (it asks WMI),
# while a Toolhelp snapshot needs no rights. Processes of other users cannot be stopped by 'siitec' anyway
function Stop-Tree([int]$RootPid) {
    if (-not ('SiitecAgent.Procs' -as [type])) {
        Add-Type -Namespace SiitecAgent -Name Procs -MemberDefinition @'
[StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
public struct PE { public uint dwSize, cntUsage, th32ProcessID; public IntPtr th32DefaultHeapID; public uint th32ModuleID, cntThreads, th32ParentProcessID; public int pcPriClassBase; public uint dwFlags; [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 260)] public string szExeFile; }
[DllImport("kernel32.dll")] static extern IntPtr CreateToolhelp32Snapshot(uint flags, uint pid);
[DllImport("kernel32.dll", CharSet = CharSet.Unicode)] static extern bool Process32FirstW(IntPtr h, ref PE e);
[DllImport("kernel32.dll", CharSet = CharSet.Unicode)] static extern bool Process32NextW(IntPtr h, ref PE e);
[DllImport("kernel32.dll")] static extern bool CloseHandle(IntPtr h);
public static uint[][] Pairs() {
    var l = new System.Collections.Generic.List<uint[]>();
    IntPtr h = CreateToolhelp32Snapshot(2, 0);
    PE e = new PE(); e.dwSize = (uint)Marshal.SizeOf(typeof(PE));
    if (Process32FirstW(h, ref e)) { do { l.Add(new uint[] { e.th32ProcessID, e.th32ParentProcessID }); } while (Process32NextW(h, ref e)); }
    CloseHandle(h);
    return l.ToArray();
}
'@
    }
    $pairs = [SiitecAgent.Procs]::Pairs()
    $start = (Get-Process -Id $RootPid -ErrorAction SilentlyContinue).StartTime
    $tree = @($RootPid); $i = 0
    while ($i -lt $tree.Count) {
        $p = $tree[$i++]
        foreach ($c in $pairs | Where-Object { $_[1] -eq $p -and $_[0] -ne $p }) {
            $cp = Get-Process -Id $c[0] -ErrorAction SilentlyContinue
            # a reused PID would have started before its "parent"
            if ($cp -and (-not $start -or -not $cp.StartTime -or $cp.StartTime -ge $start)) { $tree += [int]$c[0] }
        }
    }
    [array]::Reverse($tree)
    foreach ($p in $tree) { Stop-Process -Id $p -Force -ErrorAction SilentlyContinue }
}

function Stop-Jobs {
    $dirs = @(Get-ChildItem (Join-Path $Root 'jobs') -Directory)
    if ($Id) { $dirs = @($dirs | Where-Object { $_.Name -eq $Id }) }
    foreach ($d in $dirs) {
        $pf = Join-Path $d.FullName 'pid.txt'
        if (Test-Alive $pf) {
            $status = Join-Path $d.FullName 'status.json'
            $s = Read-Json $status
            if ($s) { $s.state = 'killed'; Write-Json $status $s }
            Stop-Tree ([int][IO.File]::ReadAllText($pf).Trim())
            Out-Line "stopped job $($d.Name)"
        }
    }
}

function Clear-Space {
    $keep = $(if ($Arg) { [int]$Arg } else { 3 })
    $before = (Get-PSDrive ((Resolve-Path $Root).Path.Substring(0, 1))).Free
    $old = Get-ChildItem (Join-Path $Root 'jobs') -Directory | Sort-Object LastWriteTime -Descending | Select-Object -Skip $keep
    foreach ($d in $old) {
        if (-not (Test-Alive (Join-Path $d.FullName 'pid.txt'))) { Remove-Item $d.FullName -Recurse -Force; Out-Line "removed job $($d.Name)" }
    }
    if (Test-Path $Uv) { Invoke-Streamed "`"$Uv`" cache clean" | Out-Null }
    $after = (Get-PSDrive ((Resolve-Path $Root).Path.Substring(0, 1))).Free
    Out-Line ('freed {0:N1} GB, {1:N1} GB free now' -f (($after - $before) / 1GB), ($after / 1GB))
}

function Get-ChatPoll {
    if (-not (Test-Path $ChatInbox)) {
        return [ordered]@{ enabled = $false; inbox_seq = 0; channels = @(); outbox_msgs = @(); wants = @(); have_files = @() }
    }
    New-Item -ItemType Directory -Force (Join-Path $Root 'chat\stage_in') | Out-Null
    $seqFile = Join-Path $ChatInbox 'seq.txt'
    $inSeq = 0
    if (Test-Path $seqFile) { try { $inSeq = [int]([IO.File]::ReadAllText($seqFile, $Utf8).Trim()) } catch { $inSeq = 0 } }
    $chFile = Join-Path $ChatInbox 'channels.json'
    $chans = @()
    if (Test-Path $chFile) { try { $chans = @(Read-Json $chFile) } catch { $chans = @() } }
    $haveFiles = @()
    $inFilesDir = Join-Path $ChatInbox 'files'
    if (Test-Path $inFilesDir) {
        $haveFiles = @(Get-ChildItem $inFilesDir -Directory -ErrorAction SilentlyContinue | ForEach-Object { $_.Name })
    }
    $msgs = @()
    $stageOut = Join-Path $Root 'chat\stage_out'
    if (Test-Path $stageOut) { Remove-Item $stageOut -Recurse -Force -ErrorAction SilentlyContinue }
    if (Test-Path $ChatOutbox) {
        $jsonFiles = @(Get-ChildItem $ChatOutbox -Filter '*.json' -File -ErrorAction SilentlyContinue | Sort-Object Name)
        foreach ($jf in $jsonFiles) {
            $baseId = [IO.Path]::GetFileNameWithoutExtension($jf.Name)
            if ($Arg -and ($baseId -le $Arg)) { continue }
            try { $m = [IO.File]::ReadAllText($jf.FullName, $Utf8) | ConvertFrom-Json } catch { continue }
            foreach ($att in @($m.files)) {
                if (-not $att -or -not $att.id) { continue }
                $srcDir = Join-Path $ChatOutbox "files\$($att.id)"
                if (Test-Path $srcDir) {
                    $dstDir = Join-Path $stageOut "$($att.id)"
                    New-Item -ItemType Directory -Force $dstDir | Out-Null
                    Copy-Item (Join-Path $srcDir '*') $dstDir -Force -ErrorAction SilentlyContinue
                }
            }
            $msgs += $m
        }
    }
    $wants = @()
    $wantDir = Join-Path $ChatOutbox 'want'
    if (Test-Path $wantDir) {
        foreach ($wf in @(Get-ChildItem $wantDir -Filter '*.want' -File -ErrorAction SilentlyContinue)) {
            $fid = [IO.Path]::GetFileNameWithoutExtension($wf.Name)
            if ($fid -and ($haveFiles -notcontains $fid)) { $wants += $fid }
        }
    }
    [ordered]@{ enabled = $true; inbox_seq = $inSeq; channels = $chans; outbox_msgs = $msgs; wants = $wants; have_files = $haveFiles }
}

function Apply-ChatPush {
    if (-not (Test-Path $ChatInbox)) { throw 'friend chat inbox not available' }
    $bundle = Join-Path $Root 'chat\stage_in\push.tgz'
    if (-not (Test-Path $bundle)) { throw 'missing chat push.tgz' }
    $unpack = Join-Path $Root 'chat\stage_in\unpacked'
    if (Test-Path $unpack) { Remove-Item $unpack -Recurse -Force }
    New-Item -ItemType Directory -Force $unpack | Out-Null
    if ((Invoke-Streamed "`"$Tar`" -xzf `"$bundle`" -C `"$unpack`"") -ne 0) { throw 'could not unpack chat push.tgz' }
    $chSrc = Join-Path $unpack 'channels.json'
    if (Test-Path $chSrc) { Copy-Item $chSrc (Join-Path $ChatInbox 'channels.json') -Force }
    $inMsgFile = Join-Path $ChatInbox 'messages.jsonl'
    $known = @{}
    if (Test-Path $inMsgFile) {
        foreach ($line in [IO.File]::ReadAllLines($inMsgFile, $Utf8)) {
            if (-not $line.Trim()) { continue }
            try { $o = $line | ConvertFrom-Json; if ($o.id) { $known[$o.id] = $true } } catch { }
        }
    }
    $newMsgSrc = Join-Path $unpack 'new_messages.jsonl'
    if (Test-Path $newMsgSrc) {
        $toAdd = New-Object Collections.Generic.List[string]
        foreach ($line in [IO.File]::ReadAllLines($newMsgSrc, $Utf8)) {
            if (-not $line.Trim()) { continue }
            try {
                $o = $line | ConvertFrom-Json
                if ($o.id -and -not $known.ContainsKey($o.id)) {
                    $known[$o.id] = $true
                    $toAdd.Add($line)
                }
            } catch { }
        }
        if ($toAdd.Count -gt 0) {
            [IO.File]::AppendAllLines($inMsgFile, $toAdd, $Utf8)
        }
    }
    $filesSrc = Join-Path $unpack 'files'
    if (Test-Path $filesSrc) {
        $inFilesDir = Join-Path $ChatInbox 'files'
        New-Item -ItemType Directory -Force $inFilesDir | Out-Null
        foreach ($fd in @(Get-ChildItem $filesSrc -Directory)) {
            $dst = Join-Path $inFilesDir $fd.Name
            New-Item -ItemType Directory -Force $dst | Out-Null
            Copy-Item (Join-Path $fd.FullName '*') $dst -Force
        }
    }
    $seqSrc = Join-Path $unpack 'seq.txt'
    if (Test-Path $seqSrc) { Copy-Item $seqSrc (Join-Path $ChatInbox 'seq.txt') -Force }
    Remove-Item (Join-Path $Root 'chat\stage_in') -Recurse -Force -ErrorAction SilentlyContinue
    Remove-Item (Join-Path $Root 'chat\stage_out') -Recurse -Force -ErrorAction SilentlyContinue
    Out-Line 'chat synced'
}

try {
    switch ($Action) {
        'doctor' { Out-Line ('@@JSON ' + ((Get-Doctor) | ConvertTo-Json -Compress -Depth 5)) }
        'prep' { New-Item -ItemType Directory -Force (Join-Path $Root "jobs\$Id") | Out-Null }
        'env-sync' { Sync-Env }
        'env-remove' { $d = Join-Path $Root "envs\$Id"; if (Test-Path $d) { Remove-Item $d -Recurse -Force }; Out-Line "removed env $Id" }
        'job' { Start-Job2 }
        'job-status' {
            $jd = Join-Path $Root "jobs\$Id"
            Out-Line ('@@JSON ' + ([IO.File]::ReadAllText((Join-Path $jd 'status.json'), $Utf8)))
            if (Test-Path (Join-Path $jd 'log.txt')) { Get-Content (Join-Path $jd 'log.txt') -Tail 40 -Encoding UTF8 | ForEach-Object { Out-Line $_ } }
        }
        'kill' { Stop-Jobs }
        'clean' { Clear-Space }
        'fingerprint' {
            $py = Join-Path $Root "envs\$EnvId\Scripts\python.exe"
            exit (Invoke-Streamed "`"$py`" `"$(Join-Path $Root 'bin\fingerprint.py')`"")
        }
        'request' {
            if (-not (Test-Path $Inbox)) { throw 'the friend window has no request inbox (old version or not installed)' }
            $text = ''
            if ($Text64) { $text = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($Text64)) }
            Write-Json (Join-Path $Inbox "$Id.json") ([ordered]@{ id = $Id; fix = $Arg; text = $text; at = (Get-Date).ToString('s') })
            Out-Line "request $Id sent: $Arg"
        }
        'request-result' {
            $r = Join-Path $Results "$Id.json"
            if (Test-Path $r) { Out-Line ('@@JSON ' + [IO.File]::ReadAllText($r, $Utf8)) } else { Out-Line '@@JSON {"state":"waiting"}' }
        }
        'chat-poll' {
            Out-Line ('@@JSON ' + ((Get-ChatPoll) | ConvertTo-Json -Compress -Depth 6))
        }
        'chat-apply' {
            Apply-ChatPush
        }
        default { throw "unknown action $Action" }
    }
} catch {
    Out-Line "@@ERROR $($_.Exception.Message)"
    exit 1
}
