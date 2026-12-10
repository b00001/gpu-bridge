<# : batch part (PowerShell reads this block as a comment)
@echo off
chcp 65001 >nul
set "BRIDGE_FILE=%~f0"
net session >nul 2>&1
if errorlevel 1 (
  echo Asking for administrator rights...
  powershell -NoProfile -Command "Start-Process -FilePath $env:BRIDGE_FILE -Verb RunAs"
  exit /b
)
powershell -NoProfile -ExecutionPolicy Bypass -Command "iex ([IO.File]::ReadAllText($env:BRIDGE_FILE, [Text.Encoding]::UTF8))"
exit /b
#>

# SIITec GPU bridge, the friend's side. Lets one team machine run GPU jobs here over SSH, through Tailscale only.
# Everything it changes is listed in menu 1 before it starts, and menu 5 puts all of it back.

$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [Text.Encoding]::UTF8
$Host.UI.RawUI.WindowTitle = 'SIITec GPU bridge'

$User      = 'siitec'
$PubKey    = 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAICXuxx7IlClNEVbwzRBoTWZ2LuFfMZZQhyzOTIcsfB+B siitec-bridge'
$TsRange   = @('100.64.0.0/10', 'fd7a:115c:a1e0::/48')
$StateDir  = Join-Path $env:ProgramData 'siitec-bridge'
$StateFile = Join-Path $StateDir 'state.json'
$SshDir    = Join-Path $env:ProgramData 'ssh'
$Config    = Join-Path $SshDir 'sshd_config'
$KeyFile   = Join-Path $SshDir 'siitec_authorized_keys'
$Sshd      = Join-Path $env:windir 'System32\OpenSSH\sshd.exe'
$RuleName  = 'siitec-bridge-ssh'
$DefRule   = 'OpenSSH-Server-In-TCP'
$Utf8      = New-Object Text.UTF8Encoding $false

function Write-Line($t, $c = 'Gray') { Write-Host $t -ForegroundColor $c }

function Get-BridgeState { if (Test-Path $StateFile) { Get-Content $StateFile -Raw | ConvertFrom-Json } }

function Save-BridgeState($s) {
    New-Item -ItemType Directory -Force $StateDir | Out-Null
    [IO.File]::WriteAllText($StateFile, ($s | ConvertTo-Json), $Utf8)
}

function Get-TailscaleExe {
    $p = Join-Path $env:ProgramFiles 'Tailscale\tailscale.exe'
    if (Test-Path $p) { $p }
}

function Get-TailscaleIp {
    $ts = Get-TailscaleExe
    if (-not $ts) { return $null }
    $ErrorActionPreference = 'Continue'
    $ip = & $ts ip -4 2>$null | Select-Object -First 1
    if ($LASTEXITCODE -eq 0 -and $ip) { $ip.Trim() }
}

function Show-Gpu {
    $smi = Get-Command nvidia-smi -ErrorAction SilentlyContinue
    if ($smi) { & $smi.Source --query-gpu=name,driver_version,memory.total --format=csv,noheader | ForEach-Object { Write-Line "  GPU: $_" 'Green' } }
    else { Write-Line '  ไม่พบ nvidia-smi: ยังไม่ได้ลงไดรเวอร์ NVIDIA หรือไม่มีการ์ด NVIDIA' 'Yellow' }
}

function Get-BridgeProcesses {
    Get-Process -IncludeUserName -ErrorAction SilentlyContinue | Where-Object { $_.UserName -like "*\$User" }
}

function Remove-ConfigBlocks([string]$text) {
    $text = [regex]::Replace($text, '(?s)# siitec-bridge begin-global.*?# siitec-bridge end-global\r?\n?', '')
    [regex]::Replace($text, '(?s)\r?\n?# siitec-bridge begin.*?# siitec-bridge end\r?\n?', "`r`n")
}

function Install-Bridge {
    Write-Line ''
    Write-Line 'เมนูนี้จะทำสิ่งต่อไปนี้บนเครื่องนี้ (ยกเลิกทั้งหมดได้ด้วยเมนู 5):' 'Cyan'
    Write-Line "  1. ติดตั้ง OpenSSH Server ของ Windows (ถ้ายังไม่มี) และตั้งให้เปิดเองตอนเปิดเครื่อง"
    Write-Line "  2. สร้าง user ธรรมดาชื่อ '$User' ไม่มีสิทธิ์ admin รหัสผ่านสุ่มที่ไม่มีใครรู้ เข้าได้ด้วยกุญแจ SSH ของทีมเท่านั้น"
    Write-Line "     user นี้เปิดไฟล์ในโฟลเดอร์ส่วนตัวของคุณไม่ได้ และจะเห็นชื่อนี้ในหน้า login ของ Windows"
    Write-Line "  3. firewall: รับ SSH (พอร์ต 22) เฉพาะจากเครือข่าย Tailscale เท่านั้น ไม่เปิดออกอินเทอร์เน็ต"
    Write-Line "  4. บันทึกสิ่งที่เปลี่ยนไว้ที่ $StateDir เพื่อใช้ตอนถอนการติดตั้ง"
    Write-Line ''
    if ((Read-Host 'พิมพ์ y เพื่อเริ่ม') -ne 'y') { return }

    Show-Gpu
    $ip = Get-TailscaleIp
    if (-not $ip) {
        Write-Line ''
        Write-Line 'ยังไม่มี Tailscale หรือยังไม่ได้ sign in' 'Yellow'
        Write-Line '  ติดตั้งจาก https://tailscale.com/download/windows แล้ว sign in จากนั้นเปิดโปรแกรมนี้ใหม่'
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
            installed_at                = (Get-Date).ToString('s')
        }
        Save-BridgeState $state
    }

    if ($cap.State -ne 'Installed') {
        Write-Line 'กำลังติดตั้ง OpenSSH Server (อาจใช้เวลาหลายนาที)...' 'Cyan'
        Add-WindowsCapability -Online -Name $cap.Name | Out-Null
    }
    Set-Service sshd -StartupType Automatic
    if (-not (Test-Path $Config)) { Start-Service sshd; Start-Sleep 2; Stop-Service sshd }
    if (-not (Test-Path (Join-Path $StateDir 'sshd_config.before'))) { Copy-Item $Config (Join-Path $StateDir 'sshd_config.before') }

    if (-not (Get-LocalUser -Name $User -ErrorAction SilentlyContinue)) {
        $chars = [char[]]((48..57) + (65..90) + (97..122))
        $pw = (-join (1..28 | ForEach-Object { $chars | Get-Random })) + 'aA1!'
        $sec = ConvertTo-SecureString $pw -AsPlainText -Force
        New-LocalUser -Name $User -Password $sec -PasswordNeverExpires -AccountNeverExpires -Description 'SIITec GPU bridge (SSH key only)' | Out-Null
        $pw = $null
        Write-Line "สร้าง user '$User' แล้ว" 'Green'
    }
    Enable-LocalUser -Name $User
    try { Add-LocalGroupMember -SID 'S-1-5-32-545' -Member $User } catch { }

    [IO.File]::WriteAllText($KeyFile, "$PubKey`n", $Utf8)
    icacls $KeyFile /inheritance:r /grant '*S-1-5-32-544:F' '*S-1-5-18:F' | Out-Null
    icacls $KeyFile /setowner '*S-1-5-18' | Out-Null

    $text = Remove-ConfigBlocks ([IO.File]::ReadAllText($Config))
    if ($state.openssh_installed_by_bridge) {
        $text = "# siitec-bridge begin-global`r`nAllowUsers $User`r`n# siitec-bridge end-global`r`n" + $text
    }
    $text = $text.TrimEnd() + "`r`n`r`n# siitec-bridge begin`r`nMatch User $User`r`n    AuthorizedKeysFile __PROGRAMDATA__/ssh/siitec_authorized_keys`r`n    PasswordAuthentication no`r`n    KbdInteractiveAuthentication no`r`n    AllowTcpForwarding no`r`n    X11Forwarding no`r`n# siitec-bridge end`r`n"
    $old = [IO.File]::ReadAllText($Config)
    [IO.File]::WriteAllText($Config, $text, $Utf8)
    $check = Start-Process -FilePath $Sshd -ArgumentList '-t' -Wait -PassThru -NoNewWindow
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
    Write-Line ''
    Write-Line 'เสร็จแล้ว' 'Green'
    Write-Line "  Tailscale IP ของเครื่องนี้: $ip   ชื่อเครื่อง: $env:COMPUTERNAME" 'Green'
    Write-Line '  ขั้นสุดท้าย: เปิด https://login.tailscale.com/admin/machines เลือกเครื่องนี้ > Share... แล้วส่งคำเชิญให้เพื่อนในทีม'
    Write-Line '  จากนั้นส่ง IP ข้างบนให้เพื่อน ดูว่ามีใครใช้อยู่ได้ที่เมนู 2'
}

function Show-Status {
    Write-Line ''
    $svc = Get-Service sshd -ErrorAction SilentlyContinue
    $u = Get-LocalUser -Name $User -ErrorAction SilentlyContinue
    Write-Line "  SSH server: $(if ($svc) { "$($svc.Status) (เปิดเองตอนเปิดเครื่อง: $($svc.StartType))" } else { 'ยังไม่ได้ติดตั้ง' })"
    Write-Line "  user '$User': $(if ($u) { if ($u.Enabled) { 'เปิดใช้' } else { 'ปิดอยู่ (หยุดชั่วคราว)' } } else { 'ไม่มี' })"
    $ip = Get-TailscaleIp
    Write-Line "  Tailscale IP: $(if ($ip) { $ip } else { 'ไม่มี / ยังไม่ sign in' })"
    Show-Gpu
    $procs = @(Get-BridgeProcesses)
    Write-Line "  โปรแกรมที่ '$User' รันอยู่ตอนนี้: $($procs.Count)" 'Cyan'
    $procs | Sort-Object CPU -Descending | Select-Object -First 15 |
        Format-Table @{n = 'โปรแกรม'; e = { $_.ProcessName } }, @{n = 'เริ่ม'; e = { $_.StartTime } }, @{n = 'CPU (วินาที)'; e = { [int]$_.CPU } }, @{n = 'RAM (MB)'; e = { [int]($_.WorkingSet64 / 1MB) } } -AutoSize | Out-Host
    Write-Line '  การเข้าเครื่องล่าสุด:' 'Cyan'
    try {
        Get-WinEvent -LogName 'OpenSSH/Operational' -MaxEvents 500 -ErrorAction Stop |
            Where-Object { $_.Message -match "Accepted publickey for $User" } | Select-Object -First 10 |
            ForEach-Object { Write-Line "    $($_.TimeCreated)  $(($_.Message -split ' from ')[1])" }
    } catch { Write-Line '    (ยังไม่มีบันทึก)' }
}

function Suspend-Bridge {
    Disable-LocalUser -Name $User -ErrorAction SilentlyContinue
    Get-BridgeProcesses | Stop-Process -Force -ErrorAction SilentlyContinue
    Stop-Service sshd -ErrorAction SilentlyContinue
    Write-Line "หยุดแล้ว: ปิด user '$User', ปิดโปรแกรมที่รันอยู่ และปิด SSH server (เปิดต่อได้ด้วยเมนู 4)" 'Green'
}

function Resume-Bridge {
    if (-not (Get-BridgeState)) { Write-Line 'ยังไม่ได้ติดตั้ง ใช้เมนู 1 ก่อน' 'Yellow'; return }
    Enable-LocalUser -Name $User
    Start-Service sshd
    Write-Line 'เปิดใช้อีกครั้งแล้ว' 'Green'
}

function Uninstall-Bridge {
    $state = Get-BridgeState
    if (-not $state) { Write-Line 'ไม่พบการติดตั้งของโปรแกรมนี้' 'Yellow'; return }
    if ((Read-Host "จะลบ user '$User' และไฟล์ทั้งหมดของ user นี้ แล้วคืนค่า SSH/firewall เดิม พิมพ์ y เพื่อยืนยัน") -ne 'y') { return }
    Get-BridgeProcesses | Stop-Process -Force -ErrorAction SilentlyContinue
    $u = Get-LocalUser -Name $User -ErrorAction SilentlyContinue
    if ($u -and $state.user_created_by_bridge) {
        $sid = $u.SID.Value
        Remove-LocalUser -Name $User
        Get-CimInstance Win32_UserProfile | Where-Object { $_.SID -eq $sid } | Remove-CimInstance
    }
    Remove-Item $KeyFile -Force -ErrorAction SilentlyContinue
    if (Test-Path $Config) { [IO.File]::WriteAllText($Config, (Remove-ConfigBlocks ([IO.File]::ReadAllText($Config))), $Utf8) }
    Remove-NetFirewallRule -Name $RuleName -ErrorAction SilentlyContinue
    if ($state.default_rule_enabled_before -eq 'True') { Enable-NetFirewallRule -Name $DefRule -ErrorAction SilentlyContinue }
    if ($state.openssh_installed_by_bridge) {
        Stop-Service sshd -ErrorAction SilentlyContinue
        $cap = Get-WindowsCapability -Online -Name 'OpenSSH.Server*' | Select-Object -First 1
        Write-Line 'กำลังถอน OpenSSH Server...' 'Cyan'
        Remove-WindowsCapability -Online -Name $cap.Name | Out-Null
    } elseif ($state.sshd_startup_before) {
        Set-Service sshd -StartupType $state.sshd_startup_before
        Restart-Service sshd -ErrorAction SilentlyContinue
    }
    Remove-Item $StateDir -Recurse -Force
    Write-Line 'ถอนการติดตั้งเรียบร้อย ทุกอย่างกลับเป็นเหมือนก่อนติดตั้ง' 'Green'
}

while ($true) {
    Write-Line ''
    Write-Line '=== SIITec GPU bridge (ฝั่งเครื่องที่ให้ยืม GPU) ===' 'Cyan'
    Write-Line '  1  ติดตั้ง / ตั้งค่าใหม่'
    Write-Line '  2  ดูสถานะ (ใครเข้ามา รันอะไรอยู่)'
    Write-Line '  3  หยุดชั่วคราว (ตัดการเชื่อมต่อทันที)'
    Write-Line '  4  เปิดใช้ต่อ'
    Write-Line '  5  ถอนการติดตั้งทั้งหมด'
    Write-Line '  0  ออก'
    $c = Read-Host 'เลือก'
    try {
        switch ($c) {
            '1' { Install-Bridge }
            '2' { Show-Status }
            '3' { Suspend-Bridge }
            '4' { Resume-Bridge }
            '5' { Uninstall-Bridge }
            '0' { exit }
        }
    } catch { Write-Line "ผิดพลาด: $($_.Exception.Message)" 'Red' }
}
