@echo off
rem Double-click this file to start keep_awake.ps1 (keep both files in the same folder).
rem Optional: add settings after %*, e.g.  -TargetWindow "Citrix" -IntervalSeconds 30
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0keep_awake.ps1" %*
echo.
pause
