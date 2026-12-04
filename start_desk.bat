@echo off
chcp 65001 > nul
title Интерактивная доска — локальный сервер

powershell -NoProfile -Command "try { $r = Invoke-WebRequest -Uri 'http://localhost:8765/api/health' -UseBasicParsing -TimeoutSec 1; if ($r.StatusCode -eq 200) { exit 0 } else { exit 1 } } catch { exit 1 }"
if %errorlevel%==0 (
    start "" "http://localhost:8765/"
    exit /b 0
)

powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0server.ps1"
