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

$font = New-Object Drawing.Font('Leelawadee UI', 10)
$bold = New-Object Drawing.Font('Leelawadee UI', 10, [Drawing.FontStyle]::Bold)
$form = New-Object Windows.Forms.Form -Property @{ Text = 'SIITec GPU Bridge (เครื่องที่ให้ยืม GPU)'; Size = '760,640'; MinimumSize = '640,520'; Font = $font; StartPosition = 'CenterScreen' }
$form.Icon = [Drawing.Icon]::ExtractAssociatedIcon("$env:windir\System32\shell32.dll")

$grid = New-Object Windows.Forms.TableLayoutPanel -Property @{ Dock = 'Fill'; ColumnCount = 1; RowCount = 6; Padding = '10,10,10,10' }
foreach ($h in 'AutoSize', 'AutoSize', 'AutoSize', 'Percent', 'AutoSize', 'Percent') {
    if ($h -eq 'Percent') { $rs = New-Object Windows.Forms.RowStyle -ArgumentList 'Percent', 50 } else { $rs = New-Object Windows.Forms.RowStyle -ArgumentList 'AutoSize' }
    $null = $grid.RowStyles.Add($rs)
}
$form.Controls.Add($grid)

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

$timer = New-Object Windows.Forms.Timer -Property @{ Interval = 5000 }
$timer.Add_Tick({ try { Update-View; Receive-Requests } catch { Add-Log "ผิดพลาด: $($_.Exception.Message)" } })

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
    } else { $timer.Start() }
})
[void]$form.ShowDialog()
