@echo off
cd /d "%~dp0"
python -c "import bleak" 2>nul
if errorlevel 1 (
    echo Installing bleak...
    pip install -r requirements.txt
)
start "" pythonw r1_gui.py || python r1_gui.py
