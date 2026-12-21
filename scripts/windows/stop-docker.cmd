@echo off
rem Fully stops Docker Desktop, the Docker Desktop service and the WSL2 VM.
taskkill /IM "Docker Desktop.exe" /T /F >nul 2>&1
powershell -NoProfile -ExecutionPolicy Bypass -Command "Start-Process powershell -Verb RunAs -Wait -WindowStyle Hidden -ArgumentList '-NoProfile','-Command','Stop-Service com.docker.service -Force -ErrorAction SilentlyContinue; & wsl.exe --shutdown'"
echo Docker stopped.
