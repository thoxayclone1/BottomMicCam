@echo off
chcp 65001 >nul
cd /d "%~dp0"
echo === BottomMicCam PC Receiver ===
python -c "import av, sounddevice, numpy, PIL" 2>nul
if errorlevel 1 (
    echo Dang cai dat thu vien Python can thiet...
    python -m pip install -r requirements.txt
)
python receiver.py
pause
