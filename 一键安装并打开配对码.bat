@echo off
chcp 65001 >nul
cd /d "%~dp0"
echo === 正在一键安装并启动 AgentBridge（含自动无线外网穿透）===
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0install-agent-bridge.ps1"
if errorlevel 1 (
  echo.
  echo 安装过程出现错误，请截图上方提示。
  pause
  exit /b 1
)
echo.
echo 正在打开配对二维码页面，请用手机扫码连接...
start "" "http://127.0.0.1:19527/pair"
timeout /t 4 >nul
