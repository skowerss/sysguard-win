@echo off
chcp 65001 >nul
pip install -r requirements.txt pyinstaller
pyinstaller --onefile --windowed --name SysGuardWin sysguard_win.py
echo.
echo Готово! Исполняемый файл: dist\SysGuardWin.exe
pause
