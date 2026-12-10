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
$DefRule   = 'OpenSSH-Server-In-TCP'
$Links     = @('CommonPrograms', 'CommonDesktopDirectory' | ForEach-Object { Join-Path ([Environment]::GetFolderPath($_)) 'SIITec GPU Bridge.lnk' })
$Utf8      = New-Object Text.UTF8Encoding $false
$Preview   = $env:BRIDGE_PREVIEW -eq '1'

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
    $ip = & $ts ip -4 2>$null | Select-Object -First 1
    if ($LASTEXITCODE -eq 0 -and $ip) { $ip.Trim() }
}

function Get-GpuText {
    $smi = Get-Command nvidia-smi -ErrorAction SilentlyContinue
    if (-not $smi) { return 'ไม่พบการ์ด NVIDIA หรือยังไม่ได้ลงไดรเวอร์' }
    (& $smi.Source --query-gpu=name,memory.total --format=csv,noheader | Select-Object -First 1) -replace ',', ' ·'
}

function Get-BridgeProcesses {
    if ($Preview) { return @() }
    @(Get-Process -IncludeUserName -ErrorAction SilentlyContinue | Where-Object { $_.UserName -like "*\$User" })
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

# Windows feature installs take minutes; run them in a job so the window keeps painting
function Invoke-Waiting([scriptblock]$Block, $Arg) {
    $job = Start-Job -ScriptBlock $Block -ArgumentList $Arg
    while ($job.State -eq 'Running') { [Windows.Forms.Application]::DoEvents(); Start-Sleep -Milliseconds 150 }
    try { Receive-Job $job -ErrorAction Stop } finally { Remove-Job $job -Force }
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
           "2. สร้าง user ธรรมดาชื่อ '$User' ไม่มีสิทธิ์ admin รหัสผ่านสุ่มที่ไม่มีใครรู้`n   เข้าได้ด้วยกุญแจ SSH ของทีมเท่านั้น เปิดไฟล์ส่วนตัวของคุณไม่ได้`n" +
           "3. firewall รับ SSH เฉพาะจากเครือข่าย Tailscale ไม่เปิดออกอินเทอร์เน็ต`n" +
           "4. ติดตั้งโปรแกรมนี้ไว้ที่ $StateDir พร้อม shortcut บน Desktop และ Start Menu`n`nเริ่มเลยไหม?"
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
            installed_at                = (Get-Date).ToString('s')
        }
        Save-BridgeState $state
    }

    if ($cap.State -ne 'Installed') {
        Add-Log 'กำลังติดตั้ง OpenSSH Server (อาจใช้เวลาหลายนาที)...'
        Invoke-Waiting { param($n) Add-WindowsCapability -Online -Name $n | Out-Null } $cap.Name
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
        Add-Log 'กำลังถอน OpenSSH Server...'
        Invoke-Waiting { param($n) Remove-WindowsCapability -Online -Name $n | Out-Null } $cap.Name
    } elseif ($state.sshd_startup_before) {
        Set-Service sshd -StartupType $state.sshd_startup_before
        Restart-Service sshd -ErrorAction SilentlyContinue
    }
    $Links | ForEach-Object { Remove-Item $_ -Force -ErrorAction SilentlyContinue }
    Remove-Item $StateDir -Recurse -Force
    Add-Log 'ถอนการติดตั้งเรียบร้อย ทุกอย่างกลับเป็นเหมือนก่อนติดตั้ง'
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
foreach ($k in 'การเชื่อมต่อ', 'Tailscale IP', 'GPU', 'user ของทีม') {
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
foreach ($k in 'ติดตั้ง / ตั้งค่าใหม่', 'หยุดชั่วคราว', 'เปิดใช้ต่อ', 'ถอนการติดตั้ง', 'รีเฟรช') {
    $btn[$k] = New-Object Windows.Forms.Button -Property @{ Text = $k; AutoSize = $true; Padding = '8,2,8,2'; Margin = '0,0,8,0' }
    $bar.Controls.Add($btn[$k])
}
$grid.Controls.Add($bar, 0, 1)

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

$timer = New-Object Windows.Forms.Timer -Property @{ Interval = 5000 }
$timer.Add_Tick({ try { Update-View } catch { } })

$form.Add_Shown({
    Update-View -Logins
    if (-not (Get-BridgeState)) { Add-Log "ยังไม่ได้ติดตั้ง กด 'ติดตั้ง / ตั้งค่าใหม่' เพื่อเริ่ม" }
    if ($Preview -and $env:BRIDGE_PREVIEW_PNG) {
        $form.Refresh()
        $bmp = New-Object Drawing.Bitmap $form.Width, $form.Height
        $form.DrawToBitmap($bmp, (New-Object Drawing.Rectangle 0, 0, $form.Width, $form.Height))
        $bmp.Save($env:BRIDGE_PREVIEW_PNG)
        $form.Close()
    } else { $timer.Start() }
})
[void]$form.ShowDialog()
