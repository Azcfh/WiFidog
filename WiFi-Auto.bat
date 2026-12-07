@echo off
setlocal
cd /d "%~dp0"
rem Open the control panel directly as the current user, no UAC popup.
rem Admin-only features (autostart task, enabling a disabled adapter) use the "elevate" button inside the panel.
start "" powershell.exe -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "%~dp0WiFi-Auto-GUI.ps1"
