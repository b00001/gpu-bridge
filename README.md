# SIITec GPU bridge

ยืม GPU (NVIDIA) จากเครื่องเพื่อนมารัน OWLv2 ผ่าน SSH แล้วส่งผลกลับมาที่เครื่องทีม
บนเครื่องเพื่อนรันแค่ขั้นหากรอบของ OWLv2 (`remote/set_cands.py`) ขั้นที่เหลือ (`my_filter`, sweep, CV, คิดคะแนน) รันบนเครื่องทีมเหมือนเดิม

การเชื่อมต่อผ่าน Tailscale เท่านั้น ไม่เปิดพอร์ตออกอินเทอร์เน็ต และเข้าได้ด้วยกุญแจ SSH ของทีมเท่านั้น
สองเครื่องไม่ต้องอยู่ Wi-Fi เดียวกัน ขอแค่ทั้งสองเครื่องต่ออินเทอร์เน็ตและ sign in Tailscale ไว้

## สำหรับเพื่อนที่ให้ยืมเครื่อง

1. ติดตั้ง Tailscale จาก https://tailscale.com/download/windows แล้ว sign in
2. ดาวน์โหลด [`SIITEC_GPU_BRIDGE.bat`](https://github.com/b00001/siitec-gpu-bridge/raw/main/friend/SIITEC_GPU_BRIDGE.bat) (คลิกขวา > Save link as) เปิดอ่านก่อนได้ เป็นข้อความล้วน
3. ดับเบิลคลิกไฟล์ แล้วกด Yes ที่หน้าขอสิทธิ์ admin จะมีหน้าต่างโปรแกรมขึ้นมา
4. กด **ติดตั้ง / ตั้งค่าใหม่** โปรแกรมจะบอกก่อนว่าจะเปลี่ยนอะไรบ้าง เสร็จแล้วจะมี shortcut "SIITec GPU Bridge" บน Desktop และ Start Menu
5. กด **แชร์เครื่องใน Tailscale** เลือกเครื่องนี้ > Share... แล้วส่งคำเชิญให้ทีม
6. กด **คัดลอก IP** แล้วส่ง IP (ขึ้นต้นด้วย 100.) ให้ทีม

ปุ่มอื่นในหน้าต่าง:

| ปุ่ม | ทำอะไร |
|---|---|
| หยุดชั่วคราว | ตัดการเชื่อมต่อและปิดโปรแกรมของ `siitec` ทันที |
| เปิดใช้ต่อ | ให้ทีมเข้าได้อีกครั้ง |
| ถอนการติดตั้ง | ลบ user `siitec` กับไฟล์ทั้งหมดของ user นี้ คืนค่า SSH กับ firewall เดิม และลบโปรแกรมกับ shortcut |
| รีเฟรช | อัปเดตสถานะและดูว่าทีมเข้าเครื่องล่าสุดเมื่อไร |

หน้าต่างแสดงสถานะ, GPU และรายการโปรแกรมที่ทีมรันอยู่บนเครื่องนี้ อัปเดตทุก 5 วินาที

**สิ่งที่โปรแกรมเปลี่ยน:**
- ติดตั้ง OpenSSH Server ของ Windows และตั้งให้เปิดเองตอนเปิดเครื่อง
- สร้าง user ธรรมดาชื่อ `siitec` ที่ไม่มีสิทธิ์ admin รหัสผ่านสุ่มที่ไม่มีใครรู้ เข้าได้ด้วยกุญแจ SSH ของทีมเท่านั้น
- เพิ่ม firewall rule ที่รับพอร์ต 22 เฉพาะจากเครือข่าย Tailscale
- เก็บตัวโปรแกรมและบันทึกสิ่งที่เปลี่ยนไว้ที่ `C:\ProgramData\siitec-bridge` และสร้าง shortcut บน Desktop กับ Start Menu

**ข้อจำกัด:**
- user `siitec` เปิดโฟลเดอร์ส่วนตัวของ user อื่นไม่ได้ตามสิทธิ์ปกติของ Windows
- ถ้าเครื่องนี้ใช้ OpenSSH Server อยู่ก่อนแล้ว โปรแกรมจะไม่แตะ firewall rule เดิมและไม่จำกัด user อื่น

## สำหรับทีม

ต้องตั้ง `SIITEC_WORK` (โฟลเดอร์ภาพ 3 ชุดและ `analysis/`) กับ `SIITEC_ORG` (repo ของผู้จัดที่มี `siitec_owl.py`) ไว้ก่อน ถ้าไม่ตั้งจะใช้ `C:/Users/zcban/siitec-work` กับ `C:/Users/zcban/siitec-org`

ติดตั้งครั้งแรก: ดับเบิลคลิก `INSTALL.bat` จะสร้าง shortcut "SIITec GPU Bridge" บน Desktop และ Start Menu แล้วเปิดโปรแกรม
(หรือเปิดตรงๆ ด้วย `BRIDGE.bat`) ในหน้าต่าง:

1. ใส่ Tailscale IP ที่เพื่อนส่งมา แล้วกด **เชื่อมต่อ** สถานะจะขึ้นสีเขียวพร้อมชื่อการ์ดถ้าต่อได้
2. กด **ติดตั้งบนเครื่องเพื่อน (ครั้งแรก)** ครั้งเดียว
3. เลือกโฟลเดอร์ที่มี `prompts.txt` เลือกชุดภาพและ fp32/fp16 แล้วกด **เริ่มหากรอบ** ผลจะขึ้นในช่องบันทึกระหว่างรัน

โปรแกรมจำ IP, โฟลเดอร์ และตัวเลือกไว้ใน `~/.siitec_bridge.json` ช่อง SIITEC_WORK/SIITEC_ORG ด้านล่างใช้แทนตัวแปร environment

ใช้จาก terminal ได้เหมือนเดิม:

```powershell
python bridge.py connect 100.x.y.z
```

```powershell
python bridge.py install
```

```powershell
python bridge.py cands ../SIITecHA_diNOO/round1/dino_viii
```

| คำสั่ง | ทำอะไร |
|---|---|
| `connect IP` | บันทึกเครื่องเพื่อนเป็น SSH host `siitec-gpu` ใน `~/.ssh/config` แล้วตรวจ GPU |
| `install` | ทำครั้งเดียว: ลง Python 3.13.7 แยกไว้ใน user `siitec` พร้อม torch และ transformers เวอร์ชันเดียวกับ venv GPU ของทีม ส่งโค้ดผู้จัดกับภาพ 3 ชุด (ราว 67 MB) และโหลดน้ำหนัก OWLv2 |
| `cands FOLDER` | ส่ง `FOLDER/prompts.txt` ไปหากรอบบน train, rot และ var แบบ fp32 กับ fp16 แล้วดึงผลกลับมาที่ `$SIITEC_WORK/analysis/remote/` |
| `check`, `run "คำสั่ง"`, `push`, `pull`, `shell` | ตรวจเครื่อง, สั่ง PowerShell หนึ่งคำสั่ง, ส่งไฟล์, ดึงไฟล์, เปิด PowerShell บนเครื่องเพื่อน |

ผลของ `cands` ถูกคัดลอกไปที่ `analysis/cands_<tag>[_16].json` (train+rot สำหรับ `offline_sim.py`) และ `analysis/var_cands_<tag>[_16].json` (สำหรับ `test_set.py`)
ถ้ามีไฟล์ชื่อนั้นอยู่แล้ว จะไม่เขียนทับ ไฟล์จากเครื่องเพื่อนยังอยู่ใน `analysis/remote/`

กุญแจของทีมอยู่ที่ `~/.ssh/siitec_gpu_ed25519` ใน repo มีแค่ public key ซึ่งฝังอยู่ในไฟล์ `.bat` ห้ามส่งไฟล์ที่ไม่มี `.pub` ให้ใคร

คะแนน fp16 ขึ้นกับรุ่นการ์ด ก่อนใช้จริงให้รัน `cands round1/dino_viii` แล้วคิดคะแนนจากไฟล์ของเครื่องเพื่อนโดยตรงใน repo ทีม (`SIITecHA_diNOO`) เทียบกับ 0.9460 (ชุดฝึก fp16 บน GTX 1650):

```powershell
python round1/tools/test_set.py $env:SIITEC_WORK/siitec_round1_train $env:SIITEC_WORK/analysis/remote/dino_viii_d927dfea3d/train_16.json round1/dino_viii
```
