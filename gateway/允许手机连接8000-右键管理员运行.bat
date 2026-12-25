@echo off
setlocal
cd /d "%~dp0"
set "LOG=%~dp0firewall-fix.log"
echo ==== AI Medbox firewall fix ==== > "%LOG%"
echo date=%date% %time% >> "%LOG%"
net session >nul 2>&1
if not errorlevel 1 goto :admin
echo [ERROR] not elevated. Right-click this file and choose Run as administrator. >> "%LOG%"
type "%LOG%"
echo.
echo Right-click this file and choose Run as administrator.
pause
exit /b 1
:admin
echo [OK] administrator >> "%LOG%"
echo --- disable inbound python.exe block rules --- >> "%LOG%"
netsh advfirewall firewall set rule name="python.exe" dir=in new enable=no >> "%LOG%" 2>&1
echo --- delete old allow rule --- >> "%LOG%"
netsh advfirewall firewall delete rule name="AI Medbox 8000 LAN" >> "%LOG%" 2>&1
echo --- add allow TCP 8000 local subnet --- >> "%LOG%"
netsh advfirewall firewall add rule name="AI Medbox 8000 LAN" dir=in action=allow protocol=TCP localport=8000 remoteip=localsubnet profile=any >> "%LOG%" 2>&1
echo --- python rules after --- >> "%LOG%"
netsh advfirewall firewall show rule name="python.exe" dir=in >> "%LOG%" 2>&1
echo --- 8000 rule after --- >> "%LOG%"
netsh advfirewall firewall show rule name="AI Medbox 8000 LAN" dir=in >> "%LOG%" 2>&1
echo --- done --- >> "%LOG%"
type "%LOG%"
pause
