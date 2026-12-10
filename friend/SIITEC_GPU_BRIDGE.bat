<# : batch part (PowerShell reads this block as a comment)
@echo off
chcp 65001 >nul
set "BRIDGE_FILE=%~f0"
net session >nul 2>&1
if errorlevel 1 (
  powershell -NoProfile -WindowStyle Hidden -Command "Start-Process -FilePath $env:BRIDGE_FILE -Verb RunAs"
  exit /b
)
start "" powershell -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -Command "iex ([IO.File]::ReadAllText($env:BRIDGE_FILE, [Text.Encoding]::UTF8))"
exit /b
#>

# SIITec GPU Bridge, the friend's side: a window that lets one team machine run GPU jobs here over SSH,
# through Tailscale only. Set up lists every change before it starts; uninstall puts all of it back.

$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Windows.Forms, System.Drawing
[Windows.Forms.Application]::EnableVisualStyles()
# the window runs without a console, so a startup error would otherwise vanish without a trace
trap { [Windows.Forms.MessageBox]::Show("SIITec GPU Bridge เปิดไม่ได้:`n`n$($_.Exception.Message)", 'ผิดพลาด', 'OK', 'Error') | Out-Null; break }

$User      = 'siitec'
$PubKey    = 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAICXuxx7IlClNEVbwzRBoTWZ2LuFfMZZQhyzOTIcsfB+B siitec-bridge'
$TsRange   = @('100.64.0.0/10', 'fd7a:115c:a1e0::/48')
$StateDir  = Join-Path $env:ProgramData 'siitec-bridge'
$StateFile = Join-Path $StateDir 'state.json'
$AppCopy   = Join-Path $StateDir 'SIITEC_GPU_BRIDGE.bat'
$SshDir    = Join-Path $env:ProgramData 'ssh'
$Config    = Join-Path $SshDir 'sshd_config'
$KeyFile   = Join-Path $SshDir 'siitec_authorized_keys'
$Sshd      = Join-Path $env:windir 'System32\OpenSSH\sshd.exe'
$RuleName  = 'siitec-bridge-ssh'
$HiddenUsers = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon\SpecialAccounts\UserList'
$DefRule   = 'OpenSSH-Server-In-TCP'
$Links     = @('CommonPrograms', 'CommonDesktopDirectory' | ForEach-Object { Join-Path ([Environment]::GetFolderPath($_)) 'SIITec GPU Bridge.lnk' })
$Utf8      = New-Object Text.UTF8Encoding $false
$Preview   = $env:BRIDGE_PREVIEW -eq '1'
# team requests: 'siitec' may only drop files into Inbox; answers go to Results, which it can read but not write
$Inbox     = Join-Path $StateDir 'inbox'
$Results   = Join-Path $StateDir 'results'
# group chat: 'siitec' writes incoming room state/files to ChatInbox, and only reads friend's outgoing messages/files from ChatOutbox
$ChatDir     = Join-Path $StateDir 'chat'
$ChatInbox   = Join-Path $ChatDir 'inbox'
$ChatOutbox  = Join-Path $ChatDir 'outbox'
$ChatCfgFile = Join-Path $ChatDir 'config.json'

# the only admin actions the team can ask for; each one runs only after the friend presses approve
$AdminFixes = [ordered]@{
    vcredist  = @{ title = 'ลง Visual C++ Runtime ของ Microsoft'
                   why   = 'โปรแกรม Python บางตัว (เช่น torch) ต้องใช้ ถ้าไม่มีจะขึ้น "DLL load failed"'
                   code  = { param($dir)
                       $exe = Join-Path $dir 'vc_redist.x64.exe'
                       [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
                       Invoke-WebRequest -UseBasicParsing 'https://aka.ms/vs/17/release/vc_redist.x64.exe' -OutFile $exe
                       $p = Start-Process $exe -ArgumentList '/install', '/quiet', '/norestart' -Wait -PassThru
                       Remove-Item $exe
                       "vc_redist exit code $($p.ExitCode)" } }
    longpaths = @{ title = 'เปิดให้ Windows รับ path ยาวเกิน 260 ตัวอักษร'
                   why   = 'แพ็กเกจบางตัวมีชื่อไฟล์ยาว ติดตั้งไม่ได้ถ้าไม่เปิด'
                   code  = { param($dir)
                       Set-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\FileSystem' -Name LongPathsEnabled -Value 1 -Type DWord
                       'LongPathsEnabled = 1' } }
    driver    = @{ title = 'เปิดหน้าดาวน์โหลดไดรเวอร์ NVIDIA'
                   why   = 'ไดรเวอร์การ์ดจอเก่าเกินกว่าที่ torch ต้องใช้ ดาวน์โหลดรุ่นล่าสุด ติดตั้ง แล้วรีสตาร์ตเครื่อง'
                   code  = { param($dir)
                       Start-Process explorer.exe 'https://www.nvidia.com/Download/index.aspx'
                       'opened the NVIDIA driver page' } }
}

Add-Type -Namespace SiitecBridge -Name Power -MemberDefinition '[DllImport("kernel32.dll")] public static extern uint SetThreadExecutionState(uint esFlags);'
$script:Awake = $false
$script:SeenTicks = 0
$script:IdleTicks = 0
$script:InRequest = $false

# ---------- machine state ----------

function Get-BridgeState { if (Test-Path $StateFile) { Get-Content $StateFile -Raw | ConvertFrom-Json } }

function Save-BridgeState($s) {
    New-Item -ItemType Directory -Force $StateDir | Out-Null
    [IO.File]::WriteAllText($StateFile, ($s | ConvertTo-Json), $Utf8)
}

function Get-TailscaleIp {
    $ErrorActionPreference = 'Continue'
    $ts = Join-Path $env:ProgramFiles 'Tailscale\tailscale.exe'
    if (-not (Test-Path $ts)) { return $null }
    # read all output before taking the first line: Select-Object -First stops tailscale.exe early, and it then exits -1
    $out = @(& $ts ip -4 2>$null)
    if ($LASTEXITCODE -eq 0 -and $out.Count -and $out[0]) { $out[0].Trim() }
}

function Get-GpuText {
    $smi = Get-Command nvidia-smi -ErrorAction SilentlyContinue
    if (-not $smi) { return 'ไม่พบการ์ด NVIDIA หรือยังไม่ได้ลงไดรเวอร์' }
    (& $smi.Source --query-gpu=name,memory.total --format=csv,noheader | Select-Object -First 1) -replace ',', ' ·'
}

function Get-BridgeProcesses {
    if ($Preview) { return @() }
    # by name while the account exists; by SID after it was deleted (Windows then shows the bare SID)
    $sids = @(Get-CimInstance Win32_UserProfile -ErrorAction SilentlyContinue | Where-Object { (Split-Path $_.LocalPath -Leaf) -match "^$User(\.|$)" } | ForEach-Object { $_.SID })
    @(Get-Process -IncludeUserName -ErrorAction SilentlyContinue | Where-Object { $_.UserName -like "*\$User" -or ($_.UserName -and $sids -contains $_.UserName) })
}

function Get-RecentLogins {
    try {
        Get-WinEvent -LogName 'OpenSSH/Operational' -MaxEvents 500 -ErrorAction Stop |
            Where-Object { $_.Message -match "Accepted publickey for $User" } | Select-Object -First 8 |
            ForEach-Object { '{0:dd/MM HH:mm}  ทีมเข้าเครื่องจาก {1}' -f $_.TimeCreated, (($_.Message -split ' from ')[1] -split ' ')[0] }
    } catch { }
}

function Remove-ConfigBlocks([string]$text) {
    $text = [regex]::Replace($text, '(?s)# siitec-bridge begin-global.*?# siitec-bridge end-global\r?\n?', '')
    [regex]::Replace($text, '(?s)\r?\n?# siitec-bridge begin.*?# siitec-bridge end\r?\n?', "`r`n")
}

# Windows feature installs take minutes; run them in a job so the window keeps painting, and show how far along it is
function Invoke-Waiting([scriptblock]$Block, $Arg, [string]$Title = 'กำลังทำงาน') {
    $job = Start-Job -ScriptBlock $Block -ArgumentList $Arg
    $t0 = Get-Date; $lastLog = $t0
    if ($progPanel) { $progPanel.Visible = $true; $progBar.Style = 'Marquee' }
    try {
        while ($job.State -eq 'Running') {
            [Windows.Forms.Application]::DoEvents(); Start-Sleep -Milliseconds 150
            if (-not $progPanel) { continue }
            $el = (Get-Date) - $t0
            $rec = $job.ChildJobs[0].Progress | Select-Object -Last 1
            $pct = $(if ($rec -and $rec.PercentComplete -ge 0) { [Math]::Min(100, $rec.PercentComplete) } else { -1 })
            $line = '{0} · ผ่านไป {1:mm\:ss}' -f $Title, $el
            if ($pct -ge 0) {
                $progBar.Style = 'Continuous'; $progBar.Value = $pct
                $line += " · $pct%"
                if ($pct -ge 3 -and $pct -lt 100) { $line += ' · เหลืออีกราว {0} นาที' -f [Math]::Ceiling($el.TotalMinutes * (100 - $pct) / $pct) }
            } else { $line += ' · Windows ยังไม่บอกเปอร์เซ็นต์ (ปกติ 3-15 นาที ขึ้นกับเน็ต)' }
            if ($rec -and $rec.StatusDescription) { $line += " · $($rec.StatusDescription)" }
            $progText.Text = $line
            if (((Get-Date) - $lastLog).TotalSeconds -ge 60) { Add-Log $line; $lastLog = Get-Date }
        }
        Receive-Job $job -ErrorAction Stop
    } finally {
        Remove-Job $job -Force
        if ($progPanel) { $progPanel.Visible = $false }
    }
}

function New-Shortcuts {
    if ($env:BRIDGE_FILE -and ((Resolve-Path $env:BRIDGE_FILE).Path -ne $AppCopy)) { Copy-Item $env:BRIDGE_FILE $AppCopy -Force }
    $sh = New-Object -ComObject WScript.Shell
    foreach ($l in $Links) {
        # WScript.Shell cannot save into a non-ASCII path (localized Desktop names), so save here and move
        $tmp = Join-Path $StateDir 'link.lnk'
        $s = $sh.CreateShortcut($tmp)
        $s.TargetPath = $AppCopy
        $s.IconLocation = "$env:windir\System32\shell32.dll,12"
        $s.Description = 'SIITec GPU Bridge'
        $s.Save()
        Move-Item -LiteralPath $tmp -Destination $l -Force
    }
}

function Install-Bridge {
    $msg = "สิ่งที่จะเปลี่ยนบนเครื่องนี้ (ปุ่ม 'ถอนการติดตั้ง' คืนค่าได้ทั้งหมด):`n`n" +
           "1. ติดตั้ง OpenSSH Server ของ Windows และตั้งให้เปิดเองตอนเปิดเครื่อง`n" +
           "2. สร้าง user ธรรมดาชื่อ '$User' ไม่มีสิทธิ์ admin รหัสผ่านสุ่มที่ไม่มีใครรู้`n   เข้าได้ด้วยกุญแจ SSH ของทีมเท่านั้น เปิดไฟล์ส่วนตัวของคุณไม่ได้ และไม่ขึ้นที่หน้า sign in`n" +
           "3. firewall รับ SSH เฉพาะจากเครือข่าย Tailscale ไม่เปิดออกอินเทอร์เน็ต`n" +
           "4. ติดตั้งโปรแกรมนี้ไว้ที่ $StateDir พร้อม shortcut บน Desktop และ Start Menu`n" +
           "5. เปิดช่องให้ทีมส่งคำขอที่ต้องใช้ admin (เช่น ลง Visual C++ Runtime) ทุกคำขอต้องให้คุณกดอนุมัติเอง`n`nเริ่มเลยไหม?"
    if ([Windows.Forms.MessageBox]::Show($msg, 'ติดตั้ง SIITec GPU Bridge', 'YesNo', 'Question') -ne 'Yes') { return }

    $ip = Get-TailscaleIp
    if (-not $ip) {
        [Windows.Forms.MessageBox]::Show("ยังไม่มี Tailscale หรือยังไม่ได้ sign in`n`nติดตั้งจากหน้าที่จะเปิดขึ้น แล้ว sign in จากนั้นกด 'ติดตั้ง' อีกครั้ง", 'ต้องมี Tailscale', 'OK', 'Information') | Out-Null
        Start-Process 'https://tailscale.com/download/windows'
        return
    }

    $state = Get-BridgeState
    $cap = Get-WindowsCapability -Online -Name 'OpenSSH.Server*' | Select-Object -First 1
    $svc = Get-Service sshd -ErrorAction SilentlyContinue
    $rule = Get-NetFirewallRule -Name $DefRule -ErrorAction SilentlyContinue
    if (-not $state) {
        $state = [pscustomobject]@{
            openssh_installed_by_bridge = ($cap.State -ne 'Installed')
            sshd_startup_before         = $(if ($svc) { "$($svc.StartType)" } else { $null })
            default_rule_enabled_before = $(if ($rule) { "$($rule.Enabled)" } else { $null })
            user_created_by_bridge      = -not (Get-LocalUser -Name $User -ErrorAction SilentlyContinue)
            ssh_dir_before              = (Test-Path $SshDir)
            installed_at                = (Get-Date).ToString('s')
        }
        Save-BridgeState $state
    }

    if ($cap.State -ne 'Installed') {
        # Windows installs features slowly, or only after a restart, while an update waits for one
        $pending = (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending') -or
                   (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired')
        if ($pending -and [Windows.Forms.MessageBox]::Show("Windows มีอัปเดตที่รอรีสตาร์ทอยู่ ถ้าติดตั้งตอนนี้อาจช้ามาก (เกิน 20 นาที) หรือต้องรีสตาร์ทก่อนถึงจะใช้ได้`n`nแนะนำ: รีสตาร์ทเครื่องก่อน แล้วค่อยกดติดตั้ง`n`nติดตั้งต่อเลยไหม?", 'มีอัปเดตรอรีสตาร์ท', 'YesNo', 'Warning') -ne 'Yes') { return }
        Add-Log 'กำลังติดตั้ง OpenSSH Server (Windows โหลดจาก Windows Update ปกติ 3-15 นาที)...'
        $null = Invoke-Waiting { param($n) Add-WindowsCapability -Online -Name $n | Select-Object -ExpandProperty RestartNeeded } $cap.Name 'ติดตั้ง OpenSSH Server'
        Add-Log 'ติดตั้ง OpenSSH Server แล้ว'
    }
    if (-not (Test-Path $Sshd) -or -not (Get-Service sshd -ErrorAction SilentlyContinue)) {
        Add-Log 'OpenSSH Server ต้องรีสตาร์ทเครื่องก่อนถึงจะใช้ได้'
        [Windows.Forms.MessageBox]::Show("ติดตั้ง OpenSSH Server แล้ว แต่ Windows ต้องรีสตาร์ทก่อนถึงจะใช้ได้`n`nรีสตาร์ทเครื่อง แล้วเปิด SIITec GPU Bridge แล้วกด 'ติดตั้ง / ตั้งค่าใหม่' อีกครั้ง (ขั้นนี้จะไม่ต้องโหลดซ้ำ)", 'ต้องรีสตาร์ท', 'OK', 'Information') | Out-Null
        return
    }
    Set-Service sshd -StartupType Automatic
    if (-not (Test-Path $Config)) { Start-Service sshd; Start-Sleep 2; Stop-Service sshd }
    if (-not (Test-Path (Join-Path $StateDir 'sshd_config.before'))) { Copy-Item $Config (Join-Path $StateDir 'sshd_config.before') }

    if (-not (Get-LocalUser -Name $User -ErrorAction SilentlyContinue)) {
        $chars = [char[]]((48..57) + (65..90) + (97..122))
        $pw = (-join (1..28 | ForEach-Object { $chars | Get-Random })) + 'aA1!'
        New-LocalUser -Name $User -Password (ConvertTo-SecureString $pw -AsPlainText -Force) -PasswordNeverExpires `
            -AccountNeverExpires -Description 'SIITec GPU bridge (SSH key only)' | Out-Null
        $pw = $null
        Add-Log "สร้าง user '$User' แล้ว"
    }
    Enable-LocalUser -Name $User
    try { Add-LocalGroupMember -SID 'S-1-5-32-545' -Member $User } catch { }
    # keep the account off the sign-in screen: nobody signs in there and its password is unknown.
    # (New-Item -Force would wipe an existing key's values, so create the key only when it is missing)
    if (-not (Test-Path $HiddenUsers)) { New-Item $HiddenUsers -Force | Out-Null }
    Set-ItemProperty $HiddenUsers -Name $User -Value 0 -Type DWord

    # this folder holds the program the shortcuts run elevated: admins write, everyone else only reads
    icacls $StateDir /inheritance:r /grant:r '*S-1-5-32-544:(OI)(CI)F' '*S-1-5-18:(OI)(CI)F' '*S-1-5-32-545:(OI)(CI)RX' | Out-Null
    New-Item -ItemType Directory -Force $Inbox, $Results | Out-Null
    icacls $Inbox /grant "${User}:(OI)(CI)M" | Out-Null
    Ensure-ChatDirs -ForceCreate

    [IO.File]::WriteAllText($KeyFile, "$PubKey`n", $Utf8)
    icacls $KeyFile /inheritance:r /grant '*S-1-5-32-544:F' '*S-1-5-18:F' | Out-Null
    icacls $KeyFile /setowner '*S-1-5-18' | Out-Null

    $old = [IO.File]::ReadAllText($Config)
    $text = Remove-ConfigBlocks $old
    if ($state.openssh_installed_by_bridge) {
        $text = "# siitec-bridge begin-global`r`nAllowUsers $User`r`n# siitec-bridge end-global`r`n" + $text
    }
    $text = $text.TrimEnd() + "`r`n`r`n# siitec-bridge begin`r`nMatch User $User`r`n    AuthorizedKeysFile __PROGRAMDATA__/ssh/siitec_authorized_keys`r`n    PasswordAuthentication no`r`n    KbdInteractiveAuthentication no`r`n    AllowTcpForwarding no`r`n    X11Forwarding no`r`n# siitec-bridge end`r`n"
    [IO.File]::WriteAllText($Config, $text, $Utf8)
    $check = Start-Process -FilePath $Sshd -ArgumentList '-t' -Wait -PassThru -WindowStyle Hidden
    if ($check.ExitCode -ne 0) {
        [IO.File]::WriteAllText($Config, $old, $Utf8)
        throw 'sshd_config ใหม่ไม่ผ่านการตรวจ จึงคืนค่าเดิมแล้ว'
    }

    if ($state.openssh_installed_by_bridge -and (Get-NetFirewallRule -Name $DefRule -ErrorAction SilentlyContinue)) {
        Disable-NetFirewallRule -Name $DefRule
    }
    Remove-NetFirewallRule -Name $RuleName -ErrorAction SilentlyContinue
    New-NetFirewallRule -Name $RuleName -DisplayName 'SIITec GPU bridge SSH (Tailscale only)' -Direction Inbound -Protocol TCP `
        -LocalPort 22 -RemoteAddress $TsRange -Action Allow -Profile Any | Out-Null
    Restart-Service sshd
    New-Shortcuts
    Add-Log "ติดตั้งเสร็จ Tailscale IP ของเครื่องนี้คือ $ip"
    [Windows.Forms.MessageBox]::Show("ติดตั้งเสร็จแล้ว`n`nขั้นสุดท้าย:`n1. กด 'แชร์เครื่องใน Tailscale' เลือกเครื่องนี้ > Share... แล้วส่งคำเชิญให้ทีม`n2. กด 'คัดลอก IP' แล้วส่ง $ip ให้ทีม", 'เสร็จแล้ว', 'OK', 'Information') | Out-Null
}

function Suspend-Bridge {
    Disable-LocalUser -Name $User -ErrorAction SilentlyContinue
    Get-BridgeProcesses | Stop-Process -Force -ErrorAction SilentlyContinue
    Stop-Service sshd -ErrorAction SilentlyContinue
    Add-Log 'หยุดชั่วคราว: ตัดการเชื่อมต่อและปิดโปรแกรมของทีมแล้ว'
}

function Resume-Bridge {
    Enable-LocalUser -Name $User
    Start-Service sshd
    Add-Log 'เปิดใช้อีกครั้งแล้ว'
}

function Uninstall-Bridge {
    $state = Get-BridgeState
    if (-not $state) { return }
    $q = "จะลบ user '$User' และไฟล์ทั้งหมดของ user นี้ คืนค่า SSH และ firewall เดิม และลบโปรแกรมนี้กับ shortcut`n`nยืนยันไหม?"
    if ([Windows.Forms.MessageBox]::Show($q, 'ถอนการติดตั้ง', 'YesNo', 'Warning') -ne 'Yes') { return }
    # every step runs even if one fails, and running this again picks up whatever is left
    $left = New-Object Collections.Generic.List[string]
    function Step($what, [scriptblock]$do) { try { & $do } catch { $left.Add($what); Add-Log "ยังลบไม่ได้: $what ($($_.Exception.Message))" } }

    # end the team's SSH sessions and programs first: Windows will not delete a profile that is still in use
    Stop-Service sshd -Force -ErrorAction SilentlyContinue
    Get-BridgeProcesses | Stop-Process -Force -ErrorAction SilentlyContinue
    if ($state.user_created_by_bridge) {
        Step "user '$User'" { if (Get-LocalUser -Name $User -ErrorAction SilentlyContinue) { Remove-LocalUser -Name $User -ErrorAction Stop } }
        Step 'การซ่อนจากหน้า sign in' { Remove-ItemProperty $HiddenUsers -Name $User -ErrorAction SilentlyContinue }
        Step "โฟลเดอร์ C:\Users\$User" {
            # the profile left behind by our user: its folder is ...\siitec and its account no longer exists
            $known = @(Get-LocalUser | ForEach-Object { $_.SID.Value })
            $profs = @(Get-CimInstance Win32_UserProfile | Where-Object { (Split-Path $_.LocalPath -Leaf) -match "^$User(\.|$)" -and $known -notcontains $_.SID })
            foreach ($p in $profs) {
                for ($i = 1; ; $i++) {
                    try { $p | Remove-CimInstance -ErrorAction Stop; break }
                    catch { if ($i -ge 10) { throw }; Get-BridgeProcesses | Stop-Process -Force -ErrorAction SilentlyContinue; Start-Sleep 3 }
                }
            }
        }
    }
    Step 'กุญแจของทีม' { Remove-Item $KeyFile -Force -ErrorAction SilentlyContinue }
    Step 'ค่า sshd_config' { if (Test-Path $Config) { [IO.File]::WriteAllText($Config, (Remove-ConfigBlocks ([IO.File]::ReadAllText($Config))), $Utf8) } }
    Step 'firewall rule' {
        Remove-NetFirewallRule -Name $RuleName -ErrorAction SilentlyContinue
        if ($state.default_rule_enabled_before -eq 'True') { Enable-NetFirewallRule -Name $DefRule -ErrorAction SilentlyContinue }
    }
    if ($state.openssh_installed_by_bridge) {
        Step 'OpenSSH Server' {
            $cap = Get-WindowsCapability -Online -Name 'OpenSSH.Server*' | Select-Object -First 1
            if ($cap.State -eq 'Installed') {
                Add-Log 'กำลังถอน OpenSSH Server...'
                Invoke-Waiting { param($n) Remove-WindowsCapability -Online -Name $n | Out-Null } $cap.Name 'ถอน OpenSSH Server'
            }
        }
        # its host keys, config and logs: OpenSSH leaves them behind, and they did not exist before we installed it
        if ($state.ssh_dir_before -ne $true) { Step $SshDir { if (Test-Path $SshDir) { Remove-Item $SshDir -Recurse -Force -ErrorAction Stop } } }
    } elseif ($state.sshd_startup_before) {
        Step 'OpenSSH Server เดิม' { Set-Service sshd -StartupType $state.sshd_startup_before; Restart-Service sshd -ErrorAction SilentlyContinue }
    }
    if ($left.Count) {
        # keep the record of what was changed, and the latest copy of this program, so the next try can finish
        if ($env:BRIDGE_FILE -and ((Resolve-Path $env:BRIDGE_FILE).Path -ne $AppCopy)) { Copy-Item $env:BRIDGE_FILE $AppCopy -Force -ErrorAction SilentlyContinue }
        [Windows.Forms.MessageBox]::Show("ถอนเกือบหมดแล้ว ยังเหลือ: $($left -join ', ')`n`nรีสตาร์ทเครื่อง แล้วเปิด SIITec GPU Bridge กด 'ถอนการติดตั้ง' อีกครั้ง จะลบส่วนที่เหลือต่อ", 'ยังถอนไม่ครบ', 'OK', 'Warning') | Out-Null
        return
    }
    $Links | ForEach-Object { Remove-Item $_ -Force -ErrorAction SilentlyContinue }
    Remove-Item $StateDir -Recurse -Force
    Add-Log 'ถอนการติดตั้งเรียบร้อย ทุกอย่างกลับเป็นเหมือนก่อนติดตั้ง'
}

# ---------- requests from the team, keep-awake, report ----------

function Show-Request([string]$Title, [string]$Why, [string]$Body, [bool]$Ask) {
    $f = New-Object Windows.Forms.Form -Property @{ Text = 'ทีมขอความช่วยเหลือ (SIITec GPU Bridge)'; Size = '640,500'; StartPosition = 'CenterScreen'
        TopMost = $true; Font = $font; FormBorderStyle = 'FixedDialog'; MaximizeBox = $false; MinimizeBox = $false }
    $g = New-Object Windows.Forms.TableLayoutPanel -Property @{ Dock = 'Fill'; ColumnCount = 1; RowCount = 4; Padding = '12,12,12,12' }
    foreach ($h in 'AutoSize', 'AutoSize', 'Percent', 'AutoSize') {
        if ($h -eq 'Percent') { $rs = New-Object Windows.Forms.RowStyle -ArgumentList 'Percent', 100 } else { $rs = New-Object Windows.Forms.RowStyle -ArgumentList 'AutoSize' }
        $null = $g.RowStyles.Add($rs)
    }
    $f.Controls.Add($g)
    $g.Controls.Add((New-Object Windows.Forms.Label -Property @{ Text = $Title; AutoSize = $true; Font = $bold; Margin = '0,0,0,6' }), 0, 0)
    $g.Controls.Add((New-Object Windows.Forms.Label -Property @{ Text = $Why; AutoSize = $true; MaximumSize = '590,0'; Margin = '0,0,0,8' }), 0, 1)
    $Body = (($Body -split "`r?`n") | ForEach-Object { $_.Trim() }) -join "`r`n"
    $tb = New-Object Windows.Forms.TextBox -Property @{ Text = $Body; Multiline = $true; ReadOnly = $true; ScrollBars = 'Both'; WordWrap = $false
        Dock = 'Fill'; Font = (New-Object Drawing.Font('Consolas', 9.5)); BackColor = 'White'; TabStop = $false }
    $g.Controls.Add($tb, 0, 2)
    $row = New-Object Windows.Forms.FlowLayoutPanel -Property @{ Dock = 'Fill'; AutoSize = $true; FlowDirection = 'RightToLeft'; Margin = '0,10,0,0' }
    if ($Ask) {
        $no = New-Object Windows.Forms.Button -Property @{ Text = 'ปฏิเสธ'; AutoSize = $true; DialogResult = 'Cancel'; Padding = '10,2,10,2' }
        $yes = New-Object Windows.Forms.Button -Property @{ Text = 'อนุมัติและรัน'; AutoSize = $true; DialogResult = 'OK'; Padding = '10,2,10,2'; Margin = '0,0,8,0' }
        $row.Controls.AddRange(@($no, $yes))
        $f.CancelButton = $no
    } else {
        $ok = New-Object Windows.Forms.Button -Property @{ Text = 'รับทราบ'; AutoSize = $true; DialogResult = 'OK'; Padding = '10,2,10,2' }
        $row.Controls.Add($ok)
    }
    $g.Controls.Add($row, 0, 3)
    # nothing preselected, and Enter means deny
    $f.Add_Shown({ $tb.SelectionLength = 0; if ($f.CancelButton) { $f.CancelButton.Focus() } })
    if ($Preview -and $env:BRIDGE_PREVIEW_DIALOG_PNG) {
        $f.Add_Shown({ $f.Refresh(); $bmp = New-Object Drawing.Bitmap $f.Width, $f.Height
            $f.DrawToBitmap($bmp, (New-Object Drawing.Rectangle 0, 0, $f.Width, $f.Height)); $bmp.Save($env:BRIDGE_PREVIEW_DIALOG_PNG); $f.Close() })
    }
    $f.ShowDialog()
}

function Invoke-Request($req) {
    $form.WindowState = 'Normal'
    $form.Activate()
    if ($req.fix -eq 'message') {
        $text = "$($req.text)"
        if ($text.Length -gt 500) { $text = $text.Substring(0, 500) }
        Add-Log "ทีมส่งข้อความ: $text"
        Show-Request 'ข้อความจากทีม' 'ทีมส่งข้อความนี้มา ไม่มีอะไรรันบนเครื่องคุณ' $text $false | Out-Null
        return [ordered]@{ state = 'seen' }
    }
    $fix = $AdminFixes[[string]$req.fix]
    if (-not $fix) { Add-Log "ไม่รับคำขอที่ไม่รู้จัก: $($req.fix)"; return [ordered]@{ state = 'unknown' } }
    $why = "$($fix.why)`n`nถ้ากดอนุมัติ โปรแกรมนี้จะรันโค้ดด้านล่างด้วยสิทธิ์ admin โค้ดนี้ฝังอยู่ในโปรแกรมของคุณเอง ทีมแก้ไม่ได้:"
    if ((Show-Request "ทีมขอ: $($fix.title)" $why $fix.code.ToString().Trim() $true) -ne 'OK') {
        Add-Log "ปฏิเสธคำขอ: $($fix.title)"
        return [ordered]@{ state = 'denied' }
    }
    Add-Log "อนุมัติ: $($fix.title) กำลังทำ..."
    $tmp = Join-Path $StateDir 'run'
    New-Item -ItemType Directory -Force $tmp | Out-Null
    try {
        $out = (Invoke-Waiting $fix.code $tmp $fix.title) -join "`n"
        Add-Log "เสร็จ: $out"
        [ordered]@{ state = 'done'; output = $out }
    } catch {
        Add-Log "ทำไม่สำเร็จ: $($_.Exception.Message)"
        [ordered]@{ state = 'failed'; output = $_.Exception.Message }
    }
}

function Receive-Requests {
    if ($Preview -or $script:InRequest -or -not (Test-Path $Inbox)) { return }
    $script:InRequest = $true
    try {
        foreach ($f in @(Get-ChildItem $Inbox -Filter '*.json' -File)) {
            # read once, then delete: what is shown and acted on is exactly what was read
            $raw = [IO.File]::ReadAllText($f.FullName, $Utf8)
            Remove-Item -LiteralPath $f.FullName -Force
            try { $req = $raw | ConvertFrom-Json } catch { continue }
            $id = [string]$req.id
            if ($id -notmatch '^[0-9a-f]{10}$') { continue }
            $answer = Join-Path $Results "$id.json"
            if (Test-Path $answer) { continue }
            $res = Invoke-Request $req
            $res.at = (Get-Date).ToString('s')
            [IO.File]::WriteAllText($answer, ($res | ConvertTo-Json -Compress), $Utf8)
        }
    } finally { $script:InRequest = $false }
}

function Set-KeepAwake([bool]$On) {
    if ($script:Awake -eq $On) { return }
    # ES_CONTINUOUS | ES_SYSTEM_REQUIRED while the team works, ES_CONTINUOUS alone to let the machine sleep again
    if ($On) { $flags = [uint32]2147483649 } else { $flags = [uint32]2147483648 }
    [void][SiitecBridge.Power]::SetThreadExecutionState($flags)
    $script:Awake = $On
    if ($On) { Add-Log 'ทีมกำลังใช้เครื่อง: กันเครื่องหลับไว้จนกว่าจะเสร็จ' } else { Add-Log 'ทีมใช้เสร็จแล้ว: เครื่องหลับได้ตามปกติ' }
}

function Copy-Report {
    $ErrorActionPreference = 'Continue'
    $ts = Join-Path $env:ProgramFiles 'Tailscale\tailscale.exe'
    $lines = @("SIITec GPU Bridge report $(Get-Date -Format s) $env:COMPUTERNAME", "Tailscale IP: $(Get-TailscaleIp)")
    if (Test-Path $ts) { $lines += @(& $ts status 2>$null | Select-Object -First 8) } else { $lines += 'Tailscale: not installed' }
    $svc = Get-Service sshd -ErrorAction SilentlyContinue
    if ($svc) { $lines += "sshd: $($svc.Status) / $($svc.StartType)" } else { $lines += 'sshd: not installed' }
    $u = Get-LocalUser -Name $User -ErrorAction SilentlyContinue
    if ($u) { $lines += "user ${User}: enabled=$($u.Enabled)" } else { $lines += "user ${User}: missing" }
    $r = Get-NetFirewallRule -Name $RuleName -ErrorAction SilentlyContinue
    if ($r) { $lines += "firewall rule: enabled=$($r.Enabled)" } else { $lines += 'firewall rule: missing' }
    $lines += "GPU: $(Get-GpuText)"
    $lines += ('disk C: free {0:N1} GB' -f ((Get-PSDrive C).Free / 1GB))
    $lines += "keep-awake: $($script:Awake) · inbox: $(Test-Path $Inbox)"
    try {
        $lines += @(Get-WinEvent -LogName 'OpenSSH/Operational' -MaxEvents 6 -ErrorAction Stop | ForEach-Object { '{0:dd/MM HH:mm} {1}' -f $_.TimeCreated, (($_.Message -split "`n")[0]) })
    } catch { }
    [Windows.Forms.Clipboard]::SetText(($lines -join "`r`n"))
    Add-Log 'คัดลอกรายงานแล้ว'
    [Windows.Forms.MessageBox]::Show("คัดลอกรายงานแล้ว วางในแชตส่งให้ทีมได้เลย (Ctrl+V)", 'รายงาน', 'OK', 'Information') | Out-Null
}

# ---------- window ----------

$script:ChatAclApplied = $false
function Ensure-ChatDirs([switch]$ForceCreate) {
    if (-not $ForceCreate -and -not (Get-BridgeState)) { return }
    $missing = (-not (Test-Path $ChatInbox)) -or (-not (Test-Path (Join-Path $ChatOutbox 'want')))
    if ($missing) {
        New-Item -ItemType Directory -Force $ChatInbox, (Join-Path $ChatInbox 'files'), $ChatOutbox, (Join-Path $ChatOutbox 'files'), (Join-Path $ChatOutbox 'want') | Out-Null
    }
    if (($ForceCreate -or $missing -or -not $script:ChatAclApplied) -and (Get-LocalUser -Name $User -ErrorAction SilentlyContinue)) {
        icacls $ChatInbox /grant "${User}:(OI)(CI)M" | Out-Null
        $script:ChatAclApplied = $true
    }
}

$font = New-Object Drawing.Font('Leelawadee UI', 10)
$bold = New-Object Drawing.Font('Leelawadee UI', 10, [Drawing.FontStyle]::Bold)
$form = New-Object Windows.Forms.Form -Property @{ Text = 'SIITec GPU Bridge (เครื่องที่ให้ยืม GPU)'; Size = '900,690'; MinimumSize = '740,560'; Font = $font; StartPosition = 'CenterScreen' }
$form.Icon = [Drawing.Icon]::ExtractAssociatedIcon("$env:windir\System32\shell32.dll")

$mainTabs = New-Object Windows.Forms.TabControl -Property @{ Dock = 'Fill'; Font = $bold }
$tabStatus = New-Object Windows.Forms.TabPage -Property @{ Text = '🖥  สถานะเครื่อง'; Font = $font; BackColor = [Drawing.SystemColors]::Control }
$tabChat   = New-Object Windows.Forms.TabPage -Property @{ Text = '💬  กลุ่มพูดคุย (ส่งไฟล์ได้)'; Font = $font; BackColor = [Drawing.Color]::FromArgb(49, 51, 56) }
$mainTabs.TabPages.AddRange(@($tabStatus, $tabChat))
$form.Controls.Add($mainTabs)

$grid = New-Object Windows.Forms.TableLayoutPanel -Property @{ Dock = 'Fill'; ColumnCount = 1; RowCount = 6; Padding = '10,10,10,10' }
foreach ($h in 'AutoSize', 'AutoSize', 'AutoSize', 'Percent', 'AutoSize', 'Percent') {
    if ($h -eq 'Percent') { $rs = New-Object Windows.Forms.RowStyle -ArgumentList 'Percent', 50 } else { $rs = New-Object Windows.Forms.RowStyle -ArgumentList 'AutoSize' }
    $null = $grid.RowStyles.Add($rs)
}
$tabStatus.Controls.Add($grid)

$box = New-Object Windows.Forms.GroupBox -Property @{ Text = 'สถานะ'; Dock = 'Fill'; AutoSize = $true; Padding = '10,6,10,10' }
$st = New-Object Windows.Forms.TableLayoutPanel -Property @{ Dock = 'Fill'; ColumnCount = 3; AutoSize = $true }
$null = $st.ColumnStyles.Add((New-Object Windows.Forms.ColumnStyle -ArgumentList 'AutoSize'))
$null = $st.ColumnStyles.Add((New-Object Windows.Forms.ColumnStyle -ArgumentList 'Percent', 100))
$null = $st.ColumnStyles.Add((New-Object Windows.Forms.ColumnStyle -ArgumentList 'AutoSize'))
$box.Controls.Add($st)
$values = @{}
$row = 0
foreach ($k in 'การเชื่อมต่อ', 'Tailscale IP', 'GPU', 'user ของทีม', 'กันเครื่องหลับ') {
    $st.Controls.Add((New-Object Windows.Forms.Label -Property @{ Text = $k; AutoSize = $true; Margin = '0,6,16,6'; ForeColor = 'DimGray' }), 0, $row)
    $values[$k] = New-Object Windows.Forms.Label -Property @{ AutoSize = $true; Margin = '0,6,0,6'; Font = $bold }
    $st.Controls.Add($values[$k], 1, $row)
    $row++
}
$btnShare = New-Object Windows.Forms.Button -Property @{ Text = 'แชร์เครื่องใน Tailscale'; AutoSize = $true }
$st.Controls.Add($btnShare, 2, 0)
$btnCopy = New-Object Windows.Forms.Button -Property @{ Text = 'คัดลอก IP'; AutoSize = $true }
$st.Controls.Add($btnCopy, 2, 1)
$grid.Controls.Add($box, 0, 0)

$bar = New-Object Windows.Forms.FlowLayoutPanel -Property @{ Dock = 'Fill'; AutoSize = $true; Margin = '0,8,0,4' }
$btn = @{}
foreach ($k in 'ติดตั้ง / ตั้งค่าใหม่', 'หยุดชั่วคราว', 'เปิดใช้ต่อ', 'ถอนการติดตั้ง', 'รีเฟรช', 'คัดลอกรายงานส่งทีม') {
    $btn[$k] = New-Object Windows.Forms.Button -Property @{ Text = $k; AutoSize = $true; Padding = '8,2,8,2'; Margin = '0,0,8,0' }
    $bar.Controls.Add($btn[$k])
}
$grid.Controls.Add($bar, 0, 1)
# shown only while a long step runs
$progPanel = New-Object Windows.Forms.FlowLayoutPanel -Property @{ AutoSize = $true; Visible = $false; Margin = '0,6,0,0'; WrapContents = $false }
$progBar = New-Object Windows.Forms.ProgressBar -Property @{ Width = 220; Height = 18; Style = 'Marquee'; MarqueeAnimationSpeed = 30; Margin = '0,2,10,0' }
$progText = New-Object Windows.Forms.Label -Property @{ AutoSize = $true; Margin = '0,3,0,0' }
$progPanel.Controls.AddRange(@($progBar, $progText))
$bar.Controls.Add($progPanel)
$bar.SetFlowBreak($btn['คัดลอกรายงานส่งทีม'], $true)

$grid.Controls.Add((New-Object Windows.Forms.Label -Property @{ Text = "โปรแกรมที่ทีมรันอยู่บนเครื่องนี้ตอนนี้ (user $User)"; AutoSize = $true; Margin = '0,8,0,2' }), 0, 2)
$list = New-Object Windows.Forms.ListView -Property @{ Dock = 'Fill'; View = 'Details'; FullRowSelect = $true }
foreach ($c in @(@('โปรแกรม', 200), @('เริ่มเมื่อ', 150), @('CPU (วินาที)', 110), @('RAM (MB)', 100))) { $null = $list.Columns.Add($c[0], $c[1]) }
$grid.Controls.Add($list, 0, 3)

$grid.Controls.Add((New-Object Windows.Forms.Label -Property @{ Text = 'บันทึก (การเข้าเครื่องล่าสุดและสิ่งที่โปรแกรมทำ)'; AutoSize = $true; Margin = '0,8,0,2' }), 0, 4)
$logBox = New-Object Windows.Forms.TextBox -Property @{ Dock = 'Fill'; Multiline = $true; ReadOnly = $true; ScrollBars = 'Vertical'; BackColor = 'White' }
$grid.Controls.Add($logBox, 0, 5)

function Add-Log($t) { $logBox.AppendText(('[{0:HH:mm:ss}] {1}' -f (Get-Date), $t) + "`r`n") }

function Update-View([switch]$Logins) {
    $state = Get-BridgeState
    $svc = Get-Service sshd -ErrorAction SilentlyContinue
    $u = Get-LocalUser -Name $User -ErrorAction SilentlyContinue
    $ip = Get-TailscaleIp
    $procs = Get-BridgeProcesses
    if (-not $state) { $text = 'ยังไม่ได้ติดตั้ง'; $color = 'DimGray' }
    elseif ($u -and -not $u.Enabled) { $text = 'หยุดชั่วคราว'; $color = 'DarkOrange' }
    elseif ($svc -and $svc.Status -eq 'Running') {
        if ($procs.Count) { $text = "เปิดอยู่ · ทีมกำลังใช้ ($($procs.Count) โปรแกรม)" } else { $text = 'เปิดอยู่ · รอทีมเชื่อมต่อ' }
        $color = 'ForestGreen'
    } else { $text = 'SSH server ปิดอยู่'; $color = 'Firebrick' }
    $values['การเชื่อมต่อ'].Text = $text
    $values['การเชื่อมต่อ'].ForeColor = $color
    if ($ip) { $values['Tailscale IP'].Text = $ip } else { $values['Tailscale IP'].Text = 'ไม่มี / ยังไม่ได้ sign in Tailscale' }
    $values['GPU'].Text = Get-GpuText
    if ($u) { $values['user ของทีม'].Text = "$User (ไม่ใช่ admin)" } else { $values['user ของทีม'].Text = '-' }
    # only a session that lasts three ticks (about 15 s) counts, so the team's quick health checks do not flip it
    if ($procs.Count) { $script:SeenTicks++; $script:IdleTicks = 0 } else { $script:IdleTicks++; $script:SeenTicks = 0 }
    if ($script:SeenTicks -ge 3) { Set-KeepAwake $true } elseif ($script:IdleTicks -ge 3) { Set-KeepAwake $false }
    if ($script:Awake) { $values['กันเครื่องหลับ'].Text = 'เปิดอยู่ (ทีมกำลังใช้เครื่อง)' } else { $values['กันเครื่องหลับ'].Text = 'ปิด (เปิดเองเมื่อทีมใช้เครื่อง)' }
    $btnCopy.Enabled = [bool]$ip
    $btn['หยุดชั่วคราว'].Enabled = [bool]($state -and $u -and $u.Enabled)
    $btn['เปิดใช้ต่อ'].Enabled = [bool]($state -and $u -and -not $u.Enabled)
    $btn['ถอนการติดตั้ง'].Enabled = [bool]$state
    $list.BeginUpdate()
    $list.Items.Clear()
    foreach ($p in ($procs | Sort-Object CPU -Descending)) {
        $it = New-Object Windows.Forms.ListViewItem $p.ProcessName
        if ($p.StartTime) { $null = $it.SubItems.Add($p.StartTime.ToString('dd/MM HH:mm:ss')) } else { $null = $it.SubItems.Add('') }
        $null = $it.SubItems.Add([string][int]$p.CPU)
        $null = $it.SubItems.Add([string][int]($p.WorkingSet64 / 1MB))
        $null = $list.Items.Add($it)
    }
    $list.EndUpdate()
    if ($Logins) { Get-RecentLogins | ForEach-Object { Add-Log $_ } }
}

function Invoke-Action([scriptblock]$Do) {
    $form.UseWaitCursor = $true
    $bar.Enabled = $false
    try { & $Do }
    catch { Add-Log "ผิดพลาด: $($_.Exception.Message)"; [Windows.Forms.MessageBox]::Show($_.Exception.Message, 'ผิดพลาด', 'OK', 'Error') | Out-Null }
    finally { $form.UseWaitCursor = $false; $bar.Enabled = $true; Update-View }
}

$btn['ติดตั้ง / ตั้งค่าใหม่'].Add_Click({ Invoke-Action { Install-Bridge } })
$btn['หยุดชั่วคราว'].Add_Click({ Invoke-Action { Suspend-Bridge } })
$btn['เปิดใช้ต่อ'].Add_Click({ Invoke-Action { Resume-Bridge } })
$btn['ถอนการติดตั้ง'].Add_Click({ Invoke-Action { Uninstall-Bridge } })
$btn['รีเฟรช'].Add_Click({ Invoke-Action { Update-View -Logins } })
$btnCopy.Add_Click({ [Windows.Forms.Clipboard]::SetText($values['Tailscale IP'].Text); Add-Log "คัดลอก IP แล้ว: $($values['Tailscale IP'].Text)" })
$btnShare.Add_Click({ Start-Process 'https://login.tailscale.com/admin/machines' })
$btn['คัดลอกรายงานส่งทีม'].Add_Click({ Invoke-Action { Copy-Report } })

# ---------- embedded Discord-style group chat (SSH sync + optional direct HTTP) ----------

$cBgTop     = [Drawing.Color]::FromArgb(30, 31, 34)
$cBgSide    = [Drawing.Color]::FromArgb(43, 45, 49)
$cBgFeed    = [Drawing.Color]::FromArgb(49, 51, 56)
$cBgCard    = [Drawing.Color]::FromArgb(35, 36, 40)
$cBgInput   = [Drawing.Color]::FromArgb(56, 58, 64)
$cFgText    = [Drawing.Color]::FromArgb(219, 222, 225)
$cFgMuted   = [Drawing.Color]::FromArgb(148, 155, 164)
$cBlurple   = [Drawing.Color]::FromArgb(88, 101, 242)
$cGreen     = [Drawing.Color]::FromArgb(45, 199, 112)
$cBlueTeam  = [Drawing.Color]::FromArgb(114, 137, 218)
$cPurpleAi  = [Drawing.Color]::FromArgb(192, 132, 252)

$script:ChatChannels    = New-Object Collections.Generic.List[string]
foreach ($dc in 'general', 'files', 'jobs') { [void]$script:ChatChannels.Add($dc) }
$script:CurrentChannel  = 'general'
$script:ChatMessages    = New-Object Collections.Generic.List[object]
$script:ChatKnownIds    = @{}
$script:ChatUnread      = @{}
$script:ChatStagedFiles = New-Object Collections.Generic.List[string]
$script:ChatTempFiles   = New-Object Collections.Generic.List[string]
$script:ChatHttpSeq     = 0
$script:ChatLoadedOnce  = $false
$script:ChannelAtts     = @()

function Format-FileSize([long]$n) {
    if ($n -lt 1024) { return "$n B" }
    if ($n -lt 1048576) { return ('{0:N1} KB' -f ($n / 1024.0)) }
    if ($n -lt 1073741824) { return ('{0:N1} MB' -f ($n / 1048576.0)) }
    return ('{0:N2} GB' -f ($n / 1073741824.0))
}

function Clean-SafeName([string]$n) {
    $b = [IO.Path]::GetFileName(($n -replace '^\s+|\s+$', ''))
    if (-not $b) { $b = 'file.bin' }
    $b = [regex]::Replace($b, '[\x00-\x1f<>:"/\\|?*]', '_')
    if ($b.Length -gt 180) { $b = $b.Substring(0, 180) }
    $b
}

function Clean-ChannelName([string]$n) {
    $s = (($n -replace '^#+', '').Trim().ToLower()) -replace '\s+', '-'
    if ($s -notmatch '^[a-z0-9_\u0E00-\u0E7F-]{1,28}$') { return $null }
    $s
}

function Load-ChatConfig {
    $cfg = @{ name = $(if ($env:USERNAME) { $env:USERNAME } else { $env:COMPUTERNAME }); server = ''; key = '' }
    if (Test-Path $ChatCfgFile) {
        try {
            $s = [IO.File]::ReadAllText($ChatCfgFile, $Utf8) | ConvertFrom-Json
            if ($s.name) { $cfg.name = [string]$s.name }
            if ($null -ne $s.server) { $cfg.server = [string]$s.server }
            if ($null -ne $s.key) { $cfg.key = [string]$s.key }
        } catch { }
    }
    $cfg
}

function Save-ChatConfig {
    if (-not (Get-BridgeState)) { return }
    Ensure-ChatDirs
    $obj = [ordered]@{ name = $chatNameBox.Text.Trim(); server = $chatServerBox.Text.Trim(); key = $chatKeyBox.Text.Trim() }
    [IO.File]::WriteAllText($ChatCfgFile, ($obj | ConvertTo-Json -Compress), $Utf8)
}

$chatCfg = Load-ChatConfig

$chatRoot = New-Object Windows.Forms.TableLayoutPanel -Property @{ Dock = 'Fill'; ColumnCount = 1; RowCount = 2; BackColor = $cBgFeed }
$null = $chatRoot.RowStyles.Add((New-Object Windows.Forms.RowStyle -ArgumentList 'AutoSize'))
$null = $chatRoot.RowStyles.Add((New-Object Windows.Forms.RowStyle -ArgumentList 'Percent', 100))
$tabChat.Controls.Add($chatRoot)

# Top bar
$chatTop = New-Object Windows.Forms.FlowLayoutPanel -Property @{ Dock = 'Fill'; AutoSize = $true; BackColor = $cBgTop; Padding = '8,6,8,6'; WrapContents = $true }
$chatTop.Controls.Add((New-Object Windows.Forms.Label -Property @{ Text = 'ชื่อของคุณ:'; AutoSize = $true; ForeColor = $cFgMuted; Margin = '0,4,4,0' }))
$chatNameBox = New-Object Windows.Forms.TextBox -Property @{ Text = $chatCfg.name; Width = 110; BackColor = $cBgInput; ForeColor = 'White'; BorderStyle = 'FixedSingle' }
$chatTop.Controls.Add($chatNameBox)
$chatTop.Controls.Add((New-Object Windows.Forms.Label -Property @{ Text = 'IP:Port ทีม (เว้นว่าง = ซิงก์ผ่าน SSH):'; AutoSize = $true; ForeColor = $cFgMuted; Margin = '10,4,4,0' }))
$chatServerBox = New-Object Windows.Forms.TextBox -Property @{ Text = $chatCfg.server; Width = 145; BackColor = $cBgInput; ForeColor = 'White'; BorderStyle = 'FixedSingle' }
$chatTop.Controls.Add($chatServerBox)
$chatTop.Controls.Add((New-Object Windows.Forms.Label -Property @{ Text = 'รหัสห้อง:'; AutoSize = $true; ForeColor = $cFgMuted; Margin = '8,4,4,0' }))
$chatKeyBox = New-Object Windows.Forms.TextBox -Property @{ Text = $chatCfg.key; Width = 65; UseSystemPasswordChar = $true; BackColor = $cBgInput; ForeColor = 'White'; BorderStyle = 'FixedSingle' }
$chatTop.Controls.Add($chatKeyBox)
$btnChatApply = New-Object Windows.Forms.Button -Property @{ Text = 'ใช้ค่านี้'; AutoSize = $true; BackColor = $cBlurple; ForeColor = 'White'; FlatStyle = 'Flat'; Margin = '6,0,8,0' }
$btnChatApply.FlatAppearance.BorderSize = 0
$chatTop.Controls.Add($btnChatApply)
$lblChatMode = New-Object Windows.Forms.Label -Property @{ Text = '● ซิงก์ผ่าน SSH อัตโนมัติ'; AutoSize = $true; ForeColor = $cGreen; Font = $bold; Margin = '4,4,0,0' }
$chatTop.Controls.Add($lblChatMode)
$chatRoot.Controls.Add($chatTop, 0, 0)

# Body: left channel list + right chat column
$chatBody = New-Object Windows.Forms.TableLayoutPanel -Property @{ Dock = 'Fill'; ColumnCount = 2; RowCount = 1; BackColor = $cBgFeed }
$null = $chatBody.ColumnStyles.Add((New-Object Windows.Forms.ColumnStyle -ArgumentList 'Absolute', 175))
$null = $chatBody.ColumnStyles.Add((New-Object Windows.Forms.ColumnStyle -ArgumentList 'Percent', 100))
$chatRoot.Controls.Add($chatBody, 0, 1)

$sidePanel = New-Object Windows.Forms.TableLayoutPanel -Property @{ Dock = 'Fill'; ColumnCount = 1; RowCount = 3; BackColor = $cBgSide; Padding = '6,8,6,8' }
$null = $sidePanel.RowStyles.Add((New-Object Windows.Forms.RowStyle -ArgumentList 'AutoSize'))
$null = $sidePanel.RowStyles.Add((New-Object Windows.Forms.RowStyle -ArgumentList 'Percent', 100))
$null = $sidePanel.RowStyles.Add((New-Object Windows.Forms.RowStyle -ArgumentList 'AutoSize'))
$sideHdr = New-Object Windows.Forms.FlowLayoutPanel -Property @{ Dock = 'Fill'; AutoSize = $true; BackColor = $cBgSide }
$sideHdr.Controls.Add((New-Object Windows.Forms.Label -Property @{ Text = 'ห้องพูดคุย'; AutoSize = $true; ForeColor = $cFgMuted; Font = $bold; Margin = '2,3,18,4' }))
$btnNewChan = New-Object Windows.Forms.Button -Property @{ Text = '+ ห้อง'; AutoSize = $true; BackColor = $cBgInput; ForeColor = 'White'; FlatStyle = 'Flat' }
$btnNewChan.FlatAppearance.BorderSize = 0
$sideHdr.Controls.Add($btnNewChan)
$sidePanel.Controls.Add($sideHdr, 0, 0)

$chatChanList = New-Object Windows.Forms.ListBox -Property @{ Dock = 'Fill'; BackColor = $cBgSide; ForeColor = $cFgText; BorderStyle = 'None'; Font = (New-Object Drawing.Font('Leelawadee UI', 10.5)) }
$sidePanel.Controls.Add($chatChanList, 0, 1)

$btnSendReportChat = New-Object Windows.Forms.Button -Property @{ Text = '📤 ส่งรายงานสถานะเข้าแชต'; Dock = 'Fill'; AutoSize = $true; BackColor = $cBgCard; ForeColor = $cFgText; FlatStyle = 'Flat'; Padding = '4,4,4,4' }
$btnSendReportChat.FlatAppearance.BorderSize = 0
$sidePanel.Controls.Add($btnSendReportChat, 0, 2)
$chatBody.Controls.Add($sidePanel, 0, 0)

# Right chat column: Header, Feed, Attachments bar, Staged bar, Composer
$rightCol = New-Object Windows.Forms.TableLayoutPanel -Property @{ Dock = 'Fill'; ColumnCount = 1; RowCount = 5; BackColor = $cBgFeed; Padding = '8,6,8,8' }
$null = $rightCol.RowStyles.Add((New-Object Windows.Forms.RowStyle -ArgumentList 'AutoSize'))
$null = $rightCol.RowStyles.Add((New-Object Windows.Forms.RowStyle -ArgumentList 'Percent', 68))
$null = $rightCol.RowStyles.Add((New-Object Windows.Forms.RowStyle -ArgumentList 'Percent', 32))
$null = $rightCol.RowStyles.Add((New-Object Windows.Forms.RowStyle -ArgumentList 'AutoSize'))
$null = $rightCol.RowStyles.Add((New-Object Windows.Forms.RowStyle -ArgumentList 'AutoSize'))
$chatBody.Controls.Add($rightCol, 1, 0)

$lblChatChanTitle = New-Object Windows.Forms.Label -Property @{ Text = '# general   · ลากไฟล์มาวางในหน้านี้ หรือกด Ctrl+V วางรูปแคปหน้าจอได้เลย'; AutoSize = $true; ForeColor = 'White'; Font = $bold; Margin = '2,0,0,6' }
$rightCol.Controls.Add($lblChatChanTitle, 0, 0)

$chatFeed = New-Object Windows.Forms.RichTextBox -Property @{ Dock = 'Fill'; ReadOnly = $true; BackColor = $cBgFeed; ForeColor = $cFgText; BorderStyle = 'None'; DetectUrls = $true; Font = (New-Object Drawing.Font('Leelawadee UI', 10)) }
$rightCol.Controls.Add($chatFeed, 0, 1)

# Attachments list + image preview split
$attSplit = New-Object Windows.Forms.TableLayoutPanel -Property @{ Dock = 'Fill'; ColumnCount = 2; RowCount = 1; BackColor = $cBgCard; Margin = '0,6,0,4'; Padding = '6,4,6,4' }
$null = $attSplit.ColumnStyles.Add((New-Object Windows.Forms.ColumnStyle -ArgumentList 'Percent', 100))
$null = $attSplit.ColumnStyles.Add((New-Object Windows.Forms.ColumnStyle -ArgumentList 'Absolute', 160))

$attLeft = New-Object Windows.Forms.TableLayoutPanel -Property @{ Dock = 'Fill'; ColumnCount = 1; RowCount = 2; BackColor = $cBgCard }
$null = $attLeft.RowStyles.Add((New-Object Windows.Forms.RowStyle -ArgumentList 'AutoSize'))
$null = $attLeft.RowStyles.Add((New-Object Windows.Forms.RowStyle -ArgumentList 'Percent', 100))
$attBar = New-Object Windows.Forms.FlowLayoutPanel -Property @{ Dock = 'Fill'; AutoSize = $true; BackColor = $cBgCard }
$attBar.Controls.Add((New-Object Windows.Forms.Label -Property @{ Text = '📎 ไฟล์ในห้องนี้ (ดับเบิลคลิกหรือเลือกแล้วกดบันทึก):'; AutoSize = $true; ForeColor = $cFgMuted; Margin = '0,4,8,2' }))
$btnSaveAtt = New-Object Windows.Forms.Button -Property @{ Text = '⬇ บันทึกไฟล์ที่เลือก...'; AutoSize = $true; BackColor = $cBlurple; ForeColor = 'White'; FlatStyle = 'Flat' }
$btnSaveAtt.FlatAppearance.BorderSize = 0
$attBar.Controls.Add($btnSaveAtt)
$attLeft.Controls.Add($attBar, 0, 0)

$attList = New-Object Windows.Forms.ListView -Property @{ Dock = 'Fill'; View = 'Details'; FullRowSelect = $true; BackColor = $cBgSide; ForeColor = 'White'; BorderStyle = 'None' }
foreach ($ac in @(@('ชื่อไฟล์', 210), @('ขนาด', 80), @('ผู้ส่ง', 90), @('สถานะ', 130))) { $null = $attList.Columns.Add($ac[0], $ac[1]) }
$attLeft.Controls.Add($attList, 0, 1)
$attSplit.Controls.Add($attLeft, 0, 0)

$attPreview = New-Object Windows.Forms.PictureBox -Property @{ Dock = 'Fill'; BackColor = $cBgTop; SizeMode = 'Zoom' }
$attSplit.Controls.Add($attPreview, 1, 0)
$rightCol.Controls.Add($attSplit, 0, 2)

# Staged outgoing attachments bar
$stagedPanel = New-Object Windows.Forms.FlowLayoutPanel -Property @{ Dock = 'Fill'; AutoSize = $true; Visible = $false; BackColor = $cBgCard; Padding = '6,4,6,4'; Margin = '0,2,0,4' }
$lblStaged = New-Object Windows.Forms.Label -Property @{ Text = ''; AutoSize = $true; ForeColor = 'White'; Margin = '0,3,8,0' }
$btnClearStaged = New-Object Windows.Forms.Button -Property @{ Text = '✕ ล้างไฟล์ที่จะส่ง'; AutoSize = $true; BackColor = $cBgInput; ForeColor = $cFgText; FlatStyle = 'Flat' }
$btnClearStaged.FlatAppearance.BorderSize = 0
$stagedPanel.Controls.AddRange(@($lblStaged, $btnClearStaged))
$rightCol.Controls.Add($stagedPanel, 0, 3)

# Composer bar
$compGrid = New-Object Windows.Forms.TableLayoutPanel -Property @{ Dock = 'Fill'; ColumnCount = 4; RowCount = 1; BackColor = $cBgInput; Padding = '4,4,4,4' }
$null = $compGrid.ColumnStyles.Add((New-Object Windows.Forms.ColumnStyle -ArgumentList 'AutoSize'))
$null = $compGrid.ColumnStyles.Add((New-Object Windows.Forms.ColumnStyle -ArgumentList 'AutoSize'))
$null = $compGrid.ColumnStyles.Add((New-Object Windows.Forms.ColumnStyle -ArgumentList 'Percent', 100))
$null = $compGrid.ColumnStyles.Add((New-Object Windows.Forms.ColumnStyle -ArgumentList 'AutoSize'))
$btnAttach = New-Object Windows.Forms.Button -Property @{ Text = '📎 แนบไฟล์'; AutoSize = $true; BackColor = $cBgSide; ForeColor = 'White'; FlatStyle = 'Flat'; Margin = '0,2,4,2'; Padding = '6,4,6,4' }
$btnAttach.FlatAppearance.BorderSize = 0
$btnPasteClip = New-Object Windows.Forms.Button -Property @{ Text = '📋 วางรูป/ไฟล์'; AutoSize = $true; BackColor = $cBgSide; ForeColor = $cFgText; FlatStyle = 'Flat'; Margin = '0,2,6,2'; Padding = '4,4,4,4' }
$btnPasteClip.FlatAppearance.BorderSize = 0
$chatInput = New-Object Windows.Forms.TextBox -Property @{ Dock = 'Fill'; Multiline = $true; Height = 42; ScrollBars = 'Vertical'; BackColor = $cBgInput; ForeColor = 'White'; BorderStyle = 'None'; Font = (New-Object Drawing.Font('Leelawadee UI', 10)) }
$btnSendChat = New-Object Windows.Forms.Button -Property @{ Text = 'ส่ง ➤'; AutoSize = $true; BackColor = $cBlurple; ForeColor = 'White'; FlatStyle = 'Flat'; Font = $bold; Margin = '6,2,0,2'; Padding = '10,4,10,4' }
$btnSendChat.FlatAppearance.BorderSize = 0
$compGrid.Controls.Add($btnAttach, 0, 0)
$compGrid.Controls.Add($btnPasteClip, 1, 0)
$compGrid.Controls.Add($chatInput, 2, 0)
$compGrid.Controls.Add($btnSendChat, 3, 0)
$rightCol.Controls.Add($compGrid, 0, 4)

function Get-ChatDirectBase {
    $u = $chatServerBox.Text.Trim()
    if (-not $u) { return '' }
    if ($u -notmatch '^https?://') { $u = "http://$u" }
    $u.TrimEnd('/')
}

function Invoke-ChatHttpJson([string]$Method, [string]$Path, $Body = $null) {
    $base = Get-ChatDirectBase
    if (-not $base) { throw 'ไม่ได้ตั้ง IP เครื่องหลัก' }
    $req = [Net.HttpWebRequest]::Create("$base$Path")
    $req.Method = $Method
    $req.Timeout = 6000
    $k = $chatKeyBox.Text.Trim()
    if ($k) { $req.Headers.Add('X-Siitec-Key', $k) }
    if ($null -ne $Body) {
        $bytes = $Utf8.GetBytes(($Body | ConvertTo-Json -Compress -Depth 6))
        $req.ContentType = 'application/json; charset=utf-8'
        $req.ContentLength = $bytes.Length
        $st = $req.GetRequestStream(); $st.Write($bytes, 0, $bytes.Length); $st.Close()
    }
    $resp = $req.GetResponse()
    try {
        $sr = New-Object IO.StreamReader($resp.GetResponseStream(), $Utf8)
        $txt = $sr.ReadToEnd(); $sr.Close()
        return ($txt | ConvertFrom-Json)
    } finally { $resp.Close() }
}

function Upload-ChatFileHttp([string]$FilePath) {
    $base = Get-ChatDirectBase
    $fi = Get-Item -LiteralPath $FilePath
    $safe = Clean-SafeName $fi.Name
    $req = [Net.HttpWebRequest]::Create("$base/api/files")
    $req.Method = 'POST'
    $req.ContentType = 'application/octet-stream'
    $req.ContentLength = $fi.Length
    $req.Timeout = [Math]::Max(30000, [int]($fi.Length / 1024) + 30000)
    $req.Headers.Add('X-File-Name', [Uri]::EscapeDataString($safe))
    $k = $chatKeyBox.Text.Trim()
    if ($k) { $req.Headers.Add('X-Siitec-Key', $k) }
    $fs = [IO.File]::OpenRead($fi.FullName)
    $rs = $req.GetRequestStream()
    try { $fs.CopyTo($rs) } finally { $rs.Close(); $fs.Close() }
    $resp = $req.GetResponse()
    try {
        $sr = New-Object IO.StreamReader($resp.GetResponseStream(), $Utf8)
        $txt = $sr.ReadToEnd(); $sr.Close()
        return ($txt | ConvertFrom-Json)
    } finally { $resp.Close() }
}

function Find-LocalChatFile([string]$Fid) {
    if (-not $Fid) { return $null }
    foreach ($root in @((Join-Path $ChatInbox "files\$Fid"), (Join-Path $ChatOutbox "files\$Fid"))) {
        if (Test-Path $root) {
            $f = Get-ChildItem -LiteralPath $root -File -ErrorAction SilentlyContinue | Where-Object { $_.Name -ne '.meta.json' } | Select-Object -First 1
            if ($f) { return $f.FullName }
        }
    }
    return $null
}

function Update-StagedBar {
    if ($script:ChatStagedFiles.Count -eq 0) {
        $stagedPanel.Visible = $false
        return
    }
    $names = @($script:ChatStagedFiles | ForEach-Object {
        $fi = Get-Item -LiteralPath $_ -ErrorAction SilentlyContinue
        if ($fi) { "$($fi.Name) ($(Format-FileSize $fi.Length))" }
    })
    $lblStaged.Text = "ไฟล์ที่จะส่ง ($($script:ChatStagedFiles.Count)): " + ($names -join ',  ')
    $stagedPanel.Visible = $true
}

function Stage-ChatFiles([string[]]$Paths) {
    foreach ($p in $Paths) {
        if ($p -and (Test-Path -LiteralPath $p -PathType Leaf) -and -not $script:ChatStagedFiles.Contains($p)) {
            [void]$script:ChatStagedFiles.Add($p)
        }
    }
    Update-StagedBar
}

function Paste-ChatClipboard([switch]$Quiet) {
    if ([Windows.Forms.Clipboard]::ContainsFileDropList()) {
        $fl = [Windows.Forms.Clipboard]::GetFileDropList()
        $arr = @(); foreach ($x in $fl) { $arr += [string]$x }
        Stage-ChatFiles $arr
        return $true
    }
    if ([Windows.Forms.Clipboard]::ContainsImage()) {
        $img = [Windows.Forms.Clipboard]::GetImage()
        if ($img) {
            $tmp = Join-Path $env:TEMP ('siitec_clip_' + (Get-Date -Format 'HHmmss_fff') + '.png')
            $img.Save($tmp, [Drawing.Imaging.ImageFormat]::Png)
            [void]$script:ChatTempFiles.Add($tmp)
            Stage-ChatFiles @($tmp)
            return $true
        }
    }
    if (-not $Quiet) {
        [Windows.Forms.MessageBox]::Show("ในคลิปบอร์ดยังไม่มีรูปภาพหรือไฟล์ที่คัดลอกไว้`n(กด Win+Shift+S แคปหน้าจอ หรือ Copy ไฟล์จาก Explorer แล้วกดวางได้เลย)", 'วางรูป/ไฟล์', 'OK', 'Information') | Out-Null
    }
    return $false
}

function Update-ChatChannelsUI {
    $chatChanList.BeginUpdate()
    $chatChanList.Items.Clear()
    $selIdx = 0
    for ($i = 0; $i -lt $script:ChatChannels.Count; $i++) {
        $ch = $script:ChatChannels[$i]
        $u = $(if ($script:ChatUnread.ContainsKey($ch)) { [int]$script:ChatUnread[$ch] } else { 0 })
        $txt = " # $ch" + $(if ($u -gt 0) { "  ($u)" } else { '' })
        [void]$chatChanList.Items.Add($txt)
        if ($ch -eq $script:CurrentChannel) { $selIdx = $i }
    }
    if ($chatChanList.Items.Count -gt 0) { $chatChanList.SelectedIndex = $selIdx }
    $chatChanList.EndUpdate()
    $lblChatChanTitle.Text = "# $($script:CurrentChannel)   · ลากไฟล์มาวางในหน้านี้ หรือกด Ctrl+V วางรูปแคปหน้าจอได้เลย"
    $tot = 0; foreach ($v in $script:ChatUnread.Values) { $tot += [int]$v }
    if ($tot -gt 0) { $tabChat.Text = "💬  กลุ่มพูดคุย ($tot ใหม่)" } else { $tabChat.Text = '💬  กลุ่มพูดคุย (ส่งไฟล์ได้)' }
}

function Append-ChatMessageToFeed($m) {
    $role = [string]$m.role
    $badgeColor = $(if ($role -eq 'friend') { $cGreen } elseif ($role -eq 'ai') { $cPurpleAi } else { $cBlueTeam })
    $badgeText  = $(if ($role -eq 'friend') { '[FRIEND] ' } elseif ($role -eq 'ai') { '[AI] ' } else { '[TEAM] ' })
    $tsStr = [string]$m.ts
    if ($tsStr.Length -ge 16) { $tsStr = "$($tsStr.Substring(8,2))/$($tsStr.Substring(5,2)) $($tsStr.Substring(11,5))" }

    $chatFeed.SelectionStart = $chatFeed.TextLength; $chatFeed.SelectionLength = 0
    $chatFeed.SelectionColor = $badgeColor; $chatFeed.SelectionFont = $bold
    $chatFeed.AppendText($badgeText + "$($m.sender) ")
    $chatFeed.SelectionColor = $cFgMuted; $chatFeed.SelectionFont = $font
    $chatFeed.AppendText(" $tsStr`r`n")
    if ($m.text) {
        $chatFeed.SelectionColor = $cFgText; $chatFeed.SelectionFont = $font
        $chatFeed.AppendText("$($m.text)`r`n")
    }
    foreach ($att in @($m.files)) {
        if (-not $att -or -not $att.id) { continue }
        $chatFeed.SelectionColor = [Drawing.Color]::FromArgb(240, 178, 50); $chatFeed.SelectionFont = $bold
        $chatFeed.AppendText("   📎 $($att.name) ($(Format-FileSize ([long]$att.size)))`r`n")
    }
    $chatFeed.AppendText("`r`n")
}

function Refresh-ChannelAttachments {
    $attList.BeginUpdate()
    $attList.Items.Clear()
    $script:ChannelAtts = @()
    $base = Get-ChatDirectBase
    foreach ($m in $script:ChatMessages) {
        if ($m.channel -ne $script:CurrentChannel) { continue }
        foreach ($att in @($m.files)) {
            if (-not $att -or -not $att.id) { continue }
            $fid = [string]$att.id
            $localP = Find-LocalChatFile $fid
            $wantP = Join-Path $ChatOutbox "want\$fid.want"
            $status = $(if ($localP) { 'พร้อมบันทึก ✔' } elseif ($base) { 'พร้อมดาวน์โหลด ✔' } elseif (Test-Path $wantP) { 'กำลังดึงจากทีม...' } else { 'กดเพื่อดึงไฟล์จากทีม' })
            $it = New-Object Windows.Forms.ListViewItem ([string]$att.name)
            [void]$it.SubItems.Add((Format-FileSize ([long]$att.size)))
            [void]$it.SubItems.Add([string]$m.sender)
            [void]$it.SubItems.Add($status)
            [void]$attList.Items.Add($it)
            $script:ChannelAtts += [pscustomobject]@{ id = $fid; name = [string]$att.name; size = [long]$att.size; local = $localP }
        }
    }
    $attList.EndUpdate()
}

function Render-CurrentChannel {
    $chatFeed.Clear()
    if ($attPreview.Image) { $old = $attPreview.Image; $attPreview.Image = $null; $old.Dispose() }
    $chMsgs = @($script:ChatMessages | Where-Object { $_.channel -eq $script:CurrentChannel })
    if ($chMsgs.Count -eq 0) {
        $chatFeed.SelectionColor = $cFgMuted
        $chatFeed.AppendText("ยินดีต้อนรับสู่ห้อง #$($script:CurrentChannel) — พิมพ์ข้อความหรือส่งไฟล์ให้ทีมได้เลย!`r`n`r`n")
    } else {
        foreach ($m in $chMsgs) { Append-ChatMessageToFeed $m }
        $chatFeed.SelectionStart = $chatFeed.TextLength; $chatFeed.ScrollToCaret()
    }
    Refresh-ChannelAttachments
}

function Ingest-ChatMessages($NewMsgs, [string[]]$Chans) {
    $chChanged = $false
    foreach ($c in @($Chans)) {
        $cc = Clean-ChannelName ([string]$c)
        if ($cc -and -not $script:ChatChannels.Contains($cc)) { [void]$script:ChatChannels.Add($cc); $chChanged = $true }
    }
    $addedHere = @()
    $myName = $chatNameBox.Text.Trim()
    $chatActive = ($mainTabs.SelectedTab -eq $tabChat)
    foreach ($m in @($NewMsgs)) {
        if (-not $m -or -not $m.id) { continue }
        $mid = [string]$m.id
        if ($script:ChatKnownIds.ContainsKey($mid)) { continue }
        $script:ChatKnownIds[$mid] = $true
        $ch = $(if ($m.channel) { [string]$m.channel } else { 'general' })
        if (-not $script:ChatChannels.Contains($ch)) { [void]$script:ChatChannels.Add($ch); $chChanged = $true }
        [void]$script:ChatMessages.Add($m)
        $fromOther = ([string]$m.sender -ne $myName) -or ([string]$m.role -ne 'friend')
        if ($ch -eq $script:CurrentChannel) {
            $addedHere += $m
            if ($script:ChatLoadedOnce -and -not $chatActive -and $fromOther) {
                $script:ChatUnread[$ch] = $(if ($script:ChatUnread.ContainsKey($ch)) { $script:ChatUnread[$ch] + 1 } else { 1 })
                $chChanged = $true
            }
        } elseif ($script:ChatLoadedOnce -and $fromOther) {
            $script:ChatUnread[$ch] = $(if ($script:ChatUnread.ContainsKey($ch)) { $script:ChatUnread[$ch] + 1 } else { 1 })
            $chChanged = $true
        }
    }
    if ($addedHere.Count -gt 0) {
        if ($script:ChatMessages.Count -eq $addedHere.Count) { Render-CurrentChannel }
        else {
            foreach ($m in $addedHere) { Append-ChatMessageToFeed $m }
            $chatFeed.SelectionStart = $chatFeed.TextLength; $chatFeed.ScrollToCaret()
            Refresh-ChannelAttachments
        }
    } else {
        # Refresh attachment availability in case a large requested file just arrived via SSH
        if ($script:ChannelAtts.Count -gt 0) { Refresh-ChannelAttachments }
    }
    if ($chChanged) { Update-ChatChannelsUI }
    $script:ChatLoadedOnce = $true
}

function Poll-FriendChat {
    if ($Preview) { return }
    Ensure-ChatDirs
    $base = Get-ChatDirectBase
    if ($base) {
        try {
            $st = Invoke-ChatHttpJson 'GET' "/api/state?after=$($script:ChatHttpSeq)"
            $lblChatMode.Text = "● เชื่อมตรงสำเร็จ ($base)"
            $lblChatMode.ForeColor = $cGreen
            Ingest-ChatMessages $st.messages $st.channels
            if ($st.seq -gt $script:ChatHttpSeq) { $script:ChatHttpSeq = [int]$st.seq }
            return
        } catch {
            $lblChatMode.Text = '● ต่อ IP ทีมไม่ได้ (สลับใช้ซิงก์ SSH)'
            $lblChatMode.ForeColor = [Drawing.Color]::DarkOrange
        }
    } else {
        $lblChatMode.Text = $(if (Get-BridgeState) { '● ซิงก์ผ่าน SSH อัตโนมัติ' } else { '● ติดตั้ง Bridge หรือใส่ IP:Port ทีมเพื่อเริ่มแชต' })
        $lblChatMode.ForeColor = $(if (Get-BridgeState) { $cGreen } else { $cFgMuted })
    }
    # Read from SSH-synced ChatInbox + local ChatOutbox
    $chans = @()
    $chFile = Join-Path $ChatInbox 'channels.json'
    if (Test-Path $chFile) { try { $chans = @([IO.File]::ReadAllText($chFile, $Utf8) | ConvertFrom-Json) } catch { } }
    $rawMsgs = New-Object Collections.Generic.List[object]
    $inMsg = Join-Path $ChatInbox 'messages.jsonl'
    if (Test-Path $inMsg) {
        foreach ($line in [IO.File]::ReadAllLines($inMsg, $Utf8)) {
            if (-not $line.Trim()) { continue }
            try { $o = $line | ConvertFrom-Json; if ($o.id) { [void]$rawMsgs.Add($o) } } catch { }
        }
    }
    if (Test-Path $ChatOutbox) {
        foreach ($jf in @(Get-ChildItem $ChatOutbox -Filter '*.json' -File -ErrorAction SilentlyContinue | Sort-Object Name)) {
            try { $o = [IO.File]::ReadAllText($jf.FullName, $Utf8) | ConvertFrom-Json; if ($o.id) { [void]$rawMsgs.Add($o) } } catch { }
        }
    }
    $sorted = @($rawMsgs | Sort-Object id)
    Ingest-ChatMessages $sorted $chans
}

function Send-FriendChatMessage([string]$OverrideText = '') {
    $txt = $(if ($OverrideText) { $OverrideText } else { $chatInput.Text.Trim() })
    $files = @($script:ChatStagedFiles)
    if (-not $txt -and $files.Count -eq 0) { return }
    Save-ChatConfig
    $who = $(if ($chatNameBox.Text.Trim()) { $chatNameBox.Text.Trim() } else { 'friend' })
    $base = Get-ChatDirectBase
    if ($base) {
        try {
            $uploaded = @()
            foreach ($fp in $files) { $uploaded += (Upload-ChatFileHttp $fp) }
            $body = [ordered]@{ channel = $script:CurrentChannel; sender = $who; role = 'friend'; text = $txt; files = $uploaded }
            $null = Invoke-ChatHttpJson 'POST' '/api/messages' $body
            if (-not $OverrideText) { $chatInput.Clear() }
            $script:ChatStagedFiles.Clear(); Update-StagedBar
            Poll-FriendChat
            return
        } catch {
            [Windows.Forms.MessageBox]::Show("ส่งตรงไปที่ $base ไม่สำเร็จ:`n$($_.Exception.Message)`n`nหากไม่ได้อยู่วงเดียวกัน ให้เว้นช่อง IP:Port ว่างไว้เพื่อส่งผ่าน SSH ซิงก์อัตโนมัติ", 'ส่งไม่สำเร็จ', 'OK', 'Warning') | Out-Null
            return
        }
    }
    if (-not (Get-BridgeState)) {
        [Windows.Forms.MessageBox]::Show("กด 'ติดตั้ง / ตั้งค่าใหม่' ที่แท็บสถานะเครื่องก่อน (หรือใส่ IP:Port เครื่องหลักของทีมถ้าอยู่ใน Tailscale/LAN เดียวกัน)", 'ยังไม่ได้ติดตั้ง', 'OK', 'Information') | Out-Null
        return
    }
    Ensure-ChatDirs
    $ms = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
    $mid = ('{0:D13}-{1}' -f $ms, ([guid]::NewGuid().ToString('N').Substring(0, 6)))
    $attMeta = @()
    foreach ($fp in $files) {
        $fi = Get-Item -LiteralPath $fp
        $safe = Clean-SafeName $fi.Name
        $fid = (Get-Date -Format 'MMddHHmmss') + '-' + ([guid]::NewGuid().ToString('N').Substring(0, 8))
        $dstDir = Join-Path $ChatOutbox "files\$fid"
        New-Item -ItemType Directory -Force $dstDir | Out-Null
        Copy-Item -LiteralPath $fi.FullName -Destination (Join-Path $dstDir $safe) -Force
        $attMeta += [ordered]@{ id = $fid; name = $safe; size = [long]$fi.Length; mime = 'application/octet-stream' }
    }
    $rec = [ordered]@{ id = $mid; channel = $script:CurrentChannel; sender = $who; role = 'friend'; ts = (Get-Date).ToString('yyyy-MM-ddTHH:mm:ssK'); text = $txt; files = $attMeta }
    [IO.File]::WriteAllText((Join-Path $ChatOutbox "$mid.json"), ($rec | ConvertTo-Json -Compress -Depth 5), $Utf8)
    if (-not $OverrideText) { $chatInput.Clear() }
    $script:ChatStagedFiles.Clear(); Update-StagedBar
    Poll-FriendChat
}

function Save-SelectedChatAttachment {
    if ($attList.SelectedIndices.Count -eq 0) {
        [Windows.Forms.MessageBox]::Show('คลิกเลือกไฟล์ในตารางไฟล์ก่อน', 'บันทึกไฟล์', 'OK', 'Information') | Out-Null
        return
    }
    $item = $script:ChannelAtts[$attList.SelectedIndices[0]]
    $localP = Find-LocalChatFile $item.id
    $base = Get-ChatDirectBase
    if (-not $localP -and -not $base) {
        if (-not (Get-BridgeState)) { return }
        Ensure-ChatDirs
        $wantP = Join-Path $ChatOutbox "want\$($item.id).want"
        [IO.File]::WriteAllText($wantP, (Get-Date).ToString('s'), $Utf8)
        Refresh-ChannelAttachments
        [Windows.Forms.MessageBox]::Show("ส่งคำขอดึงไฟล์ '$($item.name)' ไปที่เครื่องทีมแล้ว`nรอทีมซิงก์สักครู่ เมื่อสถานะขึ้น 'พร้อมบันทึก ✔' กดบันทึกอีกครั้งได้เลย", 'กำลังดึงไฟล์จากทีม', 'OK', 'Information') | Out-Null
        return
    }
    $dlg = New-Object Windows.Forms.SaveFileDialog -Property @{ Title = 'บันทึกไฟล์จากห้องแชต'; FileName = $item.name }
    if ($dlg.ShowDialog() -ne 'OK') { return }
    if ($localP) {
        Copy-Item -LiteralPath $localP -Destination $dlg.FileName -Force
        return
    }
    try {
        $req = [Net.HttpWebRequest]::Create("$base/api/files/$([Uri]::EscapeDataString($item.id))")
        $req.Method = 'GET'; $req.Timeout = 60000
        $k = $chatKeyBox.Text.Trim(); if ($k) { $req.Headers.Add('X-Siitec-Key', $k) }
        $resp = $req.GetResponse()
        $fs = [IO.File]::Create($dlg.FileName)
        try { $resp.GetResponseStream().CopyTo($fs) } finally { $fs.Close(); $resp.Close() }
    } catch {
        [Windows.Forms.MessageBox]::Show("ดาวน์โหลดไม่สำเร็จ: $($_.Exception.Message)", 'ผิดพลาด', 'OK', 'Error') | Out-Null
    }
}

$btnChatApply.Add_Click({
    Save-ChatConfig
    $script:ChatMessages.Clear(); $script:ChatKnownIds = @{}; $script:ChatHttpSeq = 0
    Render-CurrentChannel; Poll-FriendChat
})
$chatChanList.Add_SelectedIndexChanged({
    $idx = $chatChanList.SelectedIndex
    if ($idx -ge 0 -and $idx -lt $script:ChatChannels.Count) {
        $ch = $script:ChatChannels[$idx]
        if ($ch -ne $script:CurrentChannel) {
            $script:CurrentChannel = $ch
            [void]$script:ChatUnread.Remove($ch)
            Update-ChatChannelsUI
            Render-CurrentChannel
        }
    }
})
$mainTabs.Add_SelectedIndexChanged({
    if ($mainTabs.SelectedTab -eq $tabChat) {
        [void]$script:ChatUnread.Remove($script:CurrentChannel)
        Update-ChatChannelsUI
        Poll-FriendChat
    }
})
$btnNewChan.Add_Click({
    $f = New-Object Windows.Forms.Form -Property @{ Text = 'สร้างห้องใหม่'; Size = '340,150'; StartPosition = 'CenterParent'; FormBorderStyle = 'FixedDialog'; MaximizeBox = $false; MinimizeBox = $false; Font = $font }
    $lbl = New-Object Windows.Forms.Label -Property @{ Text = 'ชื่อห้อง (เช่น models, results):'; Left = 14; Top = 14; AutoSize = $true }
    $tb = New-Object Windows.Forms.TextBox -Property @{ Left = 14; Top = 40; Width = 295 }
    $ok = New-Object Windows.Forms.Button -Property @{ Text = 'สร้าง'; Left = 225; Top = 74; Width = 84; DialogResult = 'OK' }
    $f.AcceptButton = $ok; $f.Controls.AddRange(@($lbl, $tb, $ok))
    if ($f.ShowDialog() -eq 'OK') {
        $cc = Clean-ChannelName $tb.Text
        if (-not $cc) { [Windows.Forms.MessageBox]::Show('ชื่อห้องใช้ได้แค่ตัวอักษร ตัวเลข _ - ยาวไม่เกิน 28 ตัว', 'สร้างห้องไม่ได้', 'OK', 'Warning') | Out-Null; return }
        $base = Get-ChatDirectBase
        if ($base) { try { $null = Invoke-ChatHttpJson 'POST' '/api/channels' @{ name = $cc } } catch { } }
        if (-not $script:ChatChannels.Contains($cc)) { [void]$script:ChatChannels.Add($cc) }
        $script:CurrentChannel = $cc
        Update-ChatChannelsUI; Render-CurrentChannel
    }
})
$btnAttach.Add_Click({
    $dlg = New-Object Windows.Forms.OpenFileDialog -Property @{ Title = 'เลือกไฟล์ที่จะส่งในแชต'; Multiselect = $true }
    if ($dlg.ShowDialog() -eq 'OK') { Stage-ChatFiles $dlg.FileNames }
})
$btnPasteClip.Add_Click({ [void](Paste-ChatClipboard) })
$btnClearStaged.Add_Click({ $script:ChatStagedFiles.Clear(); Update-StagedBar })
$btnSendChat.Add_Click({ Send-FriendChatMessage })
$chatInput.Add_KeyDown({
    if ($_.KeyCode -eq 'Return' -and -not $_.Shift) {
        $_.SuppressKeyPress = $true
        Send-FriendChatMessage
    } elseif ($_.Control -and $_.KeyCode -eq 'V') {
        if ([Windows.Forms.Clipboard]::ContainsFileDropList() -or [Windows.Forms.Clipboard]::ContainsImage()) {
            $_.SuppressKeyPress = $true
            [void](Paste-ChatClipboard -Quiet)
        }
    }
})
$attList.Add_SelectedIndexChanged({
    if ($attPreview.Image) { $old = $attPreview.Image; $attPreview.Image = $null; $old.Dispose() }
    if ($attList.SelectedIndices.Count -eq 0) { return }
    $item = $script:ChannelAtts[$attList.SelectedIndices[0]]
    $localP = Find-LocalChatFile $item.id
    if ($localP -and ([IO.Path]::GetExtension($localP).ToLower() -in @('.png', '.jpg', '.jpeg', '.gif', '.bmp'))) {
        try {
            $bytes = [IO.File]::ReadAllBytes($localP)
            $ms = New-Object IO.MemoryStream(,$bytes)
            $attPreview.Image = [Drawing.Image]::FromStream($ms)
        } catch { }
    }
})
$attList.Add_DoubleClick({ Save-SelectedChatAttachment })
$btnSaveAtt.Add_Click({ Save-SelectedChatAttachment })
$btnSendReportChat.Add_Click({
    $ts = Join-Path $env:ProgramFiles 'Tailscale\tailscale.exe'
    $rep = @("📊 รายงานเครื่อง $env:COMPUTERNAME ($(Get-Date -Format 'HH:mm:ss'))", "Tailscale IP: $(Get-TailscaleIp)", "GPU: $(Get-GpuText)", ('Disk C: free {0:N1} GB' -f ((Get-PSDrive C).Free / 1GB)))
    $svc = Get-Service sshd -ErrorAction SilentlyContinue
    if ($svc) { $rep += "sshd: $($svc.Status)" }
    $mainTabs.SelectedTab = $tabChat
    Send-FriendChatMessage ($rep -join "`n")
})

# Drag & Drop files onto chat tab / feed / input
foreach ($dropTarget in @($tabChat, $chatFeed, $chatInput, $attList)) {
    $dropTarget.AllowDrop = $true
    $dropTarget.Add_DragEnter({
        if ($_.Data.GetDataPresent([Windows.Forms.DataFormats]::FileDrop)) { $_.Effect = [Windows.Forms.DragDropEffects]::Copy }
    })
    $dropTarget.Add_DragDrop({
        $dropped = $_.Data.GetData([Windows.Forms.DataFormats]::FileDrop)
        if ($dropped) { Stage-ChatFiles ([string[]]$dropped) }
    })
}

Update-ChatChannelsUI
Render-CurrentChannel

$timer = New-Object Windows.Forms.Timer -Property @{ Interval = 5000 }
$timer.Add_Tick({ try { Update-View; Receive-Requests; Poll-FriendChat } catch { Add-Log "ผิดพลาด: $($_.Exception.Message)" } })
$chatFastTimer = New-Object Windows.Forms.Timer -Property @{ Interval = 2000 }
$chatFastTimer.Add_Tick({ try { if ($mainTabs.SelectedTab -eq $tabChat) { Poll-FriendChat } } catch { } })

$form.Add_Shown({
    Update-View -Logins
    if (-not (Get-BridgeState)) { Add-Log "ยังไม่ได้ติดตั้ง กด 'ติดตั้ง / ตั้งค่าใหม่' เพื่อเริ่ม" }
    else { Add-Log 'เปิดหน้าต่างนี้ทิ้งไว้ (ย่อได้) ระหว่างที่ทีมใช้เครื่อง เพื่อรับคำขอจากทีมและกันเครื่องหลับ' }
    if ($Preview -and $env:BRIDGE_PREVIEW_DIALOG_PNG) {
        $fx = $AdminFixes['vcredist']
        Show-Request "ทีมขอ: $($fx.title)" "$($fx.why)`n`nถ้ากดอนุมัติ โปรแกรมนี้จะรันโค้ดด้านล่างด้วยสิทธิ์ admin โค้ดนี้ฝังอยู่ในโปรแกรมของคุณเอง ทีมแก้ไม่ได้:" $fx.code.ToString().Trim() $true | Out-Null
    }
    if ($Preview -and $env:BRIDGE_PREVIEW_PROGRESS) {
        # a fake long step that reports progress like DISM does, to check the bar and the time estimate
        $snap = New-Object Windows.Forms.Timer -Property @{ Interval = 5000 }
        $snap.Add_Tick({ $snap.Stop(); $form.Refresh(); $bm = New-Object Drawing.Bitmap $form.Width, $form.Height
            $form.DrawToBitmap($bm, (New-Object Drawing.Rectangle 0, 0, $form.Width, $form.Height)); $bm.Save($env:BRIDGE_PREVIEW_PROGRESS) })
        $snap.Start()
        Invoke-Waiting { foreach ($i in 0..7) { Write-Progress -Activity 'Add-WindowsCapability' -Status 'Downloading' -PercentComplete ($i * 6); Start-Sleep 1 } } $null 'ติดตั้ง OpenSSH Server'
        $form.Close(); return
    }
    if ($Preview -and $env:BRIDGE_PREVIEW_PNG) {
        $form.Refresh()
        $bmp = New-Object Drawing.Bitmap $form.Width, $form.Height
        $form.DrawToBitmap($bmp, (New-Object Drawing.Rectangle 0, 0, $form.Width, $form.Height))
        $bmp.Save($env:BRIDGE_PREVIEW_PNG)
        $form.Close()
    } else {
        Ensure-ChatDirs
        Poll-FriendChat
        $timer.Start()
        $chatFastTimer.Start()
    }
})
$form.Add_FormClosed({
    foreach ($tf in $script:ChatTempFiles) { Remove-Item -LiteralPath $tf -Force -ErrorAction SilentlyContinue }
})
[void]$form.ShowDialog()
