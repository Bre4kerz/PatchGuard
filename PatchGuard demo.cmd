@echo off
rem Opens the window with invented servers. It does not touch the network, install or reboot anything.
start "PatchGuard demo" powershell.exe -NoProfile -WindowStyle Minimized -ExecutionPolicy Bypass -File "%~dp0Start-PatchGuard.ps1" -Demo
