@echo off
chcp 65001 > nul
title Интерактивная доска — локальный сервер

powershell -NoProfile -Command "$ErrorActionPreference='SilentlyContinue'; $pf=Join-Path $env:TEMP 'interactive_desk_port.txt'; $ports=@(); if(Test-Path $pf){$v=(Get-Content $pf -Raw).Trim(); if($v -match '^\d+$'){$ports+=[int]$v}}; if($ports -notcontains 8765){$ports+=8765}; foreach($p in $ports){try{$r=Invoke-RestMethod -Uri ('http://localhost:{0}/api/health' -f $p) -TimeoutSec 2; if($r.ok -eq $true -and $r.storage -eq 'disk'){Start-Process ('http://localhost:{0}/' -f $p); exit 0}}catch{}}; exit 1"
if %errorlevel%==0 exit /b 0

powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0server.ps1"
if %errorlevel% neq 0 (
    echo.
    echo Сервер завершился с ошибкой. Нажмите любую клавишу для выхода...
    pause > nul
)
