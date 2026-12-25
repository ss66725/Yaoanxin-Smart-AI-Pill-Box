@echo off
chcp 65001 >nul
cd /d "%~dp0"
echo ========================================================
echo  TokenHub 一键配置：先复制新 API Key，再双击本文件
echo ========================================================
echo.
echo 1) 去 https://console.cloud.tencent.com/tokenhub/apikey
echo    删除旧 key，创建新 key，复制它（Ctrl+C）
echo 2) 回到这里按回车
echo.
pause >nul
where python >nul 2>nul
if %errorlevel%==0 (
  python setup_key.py
) else (
  py setup_key.py
)
echo.
pause
