@echo off
setlocal
chcp 65001 >nul
cd /d "%~dp0"

if not exist ".venv\Scripts\python.exe" (
    echo [x] 未找到 .venv\Scripts\python.exe
    echo     请先在 medbox-gateway 目录创建虚拟环境并安装依赖：
    echo       python -m venv .venv
    echo       .venv\Scripts\python.exe -m pip install -r requirements.txt -i https://mirrors.aliyun.com/pypi/simple
    pause
    exit /b 1
)

echo [i] 启动 AI 智能药盒网关: http://0.0.0.0:8000
echo [i] 手机与电脑需在同一 WiFi/热点；本机 IP 用 ipconfig 查看；首次运行请放行 Windows 防火墙 8000 端口
echo [i] 开关来自 .env：MOCK_DEVICE / MOCK_OPEN_SECONDS / TOKENHUB_MOCK / SEED_DEMO / DB_PATH
echo [i] 本脚本不会打印任何密钥；按 Ctrl+C 停止
echo.

".venv\Scripts\python.exe" -m uvicorn app:app --host 0.0.0.0 --port 8000
set "EXITCODE=%ERRORLEVEL%"

if not "%EXITCODE%"=="0" (
    echo.
    echo [x] 网关已退出，退出码 %EXITCODE%。请查看上方错误信息。
    pause
)

endlocal & exit /b %EXITCODE%
