$ErrorActionPreference = 'Stop'
Write-Host "=== 卸载 AgentBridge 开机自启与后台服务 ===" -ForegroundColor Yellow

$update = Join-Path $PSScriptRoot 'scripts\update-windows.ps1'
if (Test-Path -LiteralPath $update) { & $update -Unregister }

$runKey = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run'
if (Get-ItemProperty -Path $runKey -Name 'AgentBridgeHub' -ErrorAction SilentlyContinue) {
  Remove-ItemProperty -Path $runKey -Name 'AgentBridgeHub'
  Write-Host "已移除 Windows 开机自启项 (AgentBridgeHub)" -ForegroundColor Green
} else {
  Write-Host "未检测到开机自启项" -ForegroundColor DarkGray
}

$procs = Get-Process agent-bridge-hub -ErrorAction SilentlyContinue
if ($procs) {
  $procs | Stop-Process -Force
  Write-Host "已停止后台 AgentBridge Rust Hub 进程" -ForegroundColor Green
}

Write-Host "完成。如需恢复 DeepSeek Harness 原始配置，可将 ~/.dsh/profiles/desktop/cordis.patch.yml.agent-bridge.bak 改回原名。" -ForegroundColor Cyan
