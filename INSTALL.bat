@echo off
chcp 65001 >nul
python "%~dp0bridge_gui.py" --install-shortcuts
if errorlevel 1 (
  echo ติดตั้งไม่สำเร็จ: ต้องมี Python 3 ที่เรียกด้วยคำสั่ง python ได้
  pause
  exit /b 1
)
echo เสร็จแล้ว เปิดโปรแกรมจาก Desktop หรือ Start Menu ได้เลย
start "" pythonw "%~dp0bridge_gui.py"
timeout /t 3 >nul
