@echo off
rem Opens the PatchGuard window. Windows asks for administrator permission.
start "PatchGuard" powershell.exe -NoProfile -WindowStyle Minimized -ExecutionPolicy Bypass -File "%~dp0Start-PatchGuard.ps1"
