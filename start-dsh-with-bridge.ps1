param(
  [int]$Port = 19527,
  [string]$PublicUrl = ''
)

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $MyInvocation.MyCommand.Path
$distExe = Join-Path $root 'dist\agent-bridge-hub.exe'
$releaseExe = 'E:\agent-bridge-target\release\agent-bridge-hub.exe'

$hubExe = if (Test-Path $distExe) { $distExe } elseif (Test-Path $releaseExe) { $releaseExe } else { $null }
if (-not $hubExe) {
  Write-Host "首次运行，正在编译 Rust Hub (agent-bridge-hub.exe)..." -ForegroundColor Cyan
  Push-Location $root
  cargo build --release --bin agent-bridge-hub
  Pop-Location
  New-Item -ItemType Directory -Force -Path (Join-Path $root 'dist') | Out-Null
  Copy-Item -Force $releaseExe $distExe
  $hubExe = $distExe
}

$hubArgs = @('--port', "$Port")
if ($PublicUrl) {
  $hubArgs += @('--public-url', $PublicUrl)
}

Write-Host "启动 AgentBridge Rust Hub（你的 DeepSeek Harness 桌面客户端已配置插件，会自动连接此 Hub）..." -ForegroundColor Green
Write-Host "电脑扫码配对页: http://127.0.0.1:$Port/pair" -ForegroundColor Yellow
& $hubExe @hubArgs
