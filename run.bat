@echo off
chcp 65001 >nul
python -c "import psutil" 2>nul || pip install -r requirements.txt
start "" pythonw sysguard_win.py
