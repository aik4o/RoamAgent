param(
  [int]$Port = 19527,
  [switch]$NoStart
)

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $MyInvocation.MyCommand.Path
$distExe = Join-Path $root 'dist\agent-bridge-hub.exe'
$releaseExe = 'E:\agent-bridge-target\release\agent-bridge-hub.exe'
$silentVbs = Join-Path $root 'start-hub-silent.vbs'

Write-Host "=== AgentBridge 一键安装与开机自启配置 ===" -ForegroundColor Cyan

# 1. Ensure Rust Hub binary exists
if (-not (Test-Path $distExe)) {
  if (Test-Path $releaseExe) {
    New-Item -ItemType Directory -Force -Path (Join-Path $root 'dist') | Out-Null
    Copy-Item -Force $releaseExe $distExe
  } else {
    Write-Host "未找到 dist\agent-bridge-hub.exe，正在编译..." -ForegroundColor Yellow
    Push-Location $root
    cargo build --release --bin agent-bridge-hub
    Pop-Location
    New-Item -ItemType Directory -Force -Path (Join-Path $root 'dist') | Out-Null
    Copy-Item -Force $releaseExe $distExe
  }
}
Write-Host "[1/4] Rust Hub 后台服务就绪: $distExe" -ForegroundColor Green

# 2. Auto-register DeepSeek Harness desktop plugin if ~/.dsh/profiles/desktop exists
$dshProfileDir = Join-Path $env:USERPROFILE '.dsh\profiles\desktop'
$dshPatchFile = Join-Path $dshProfileDir 'cordis.patch.yml'
$pluginEntry = Join-Path $root 'packages\dsh-bridge-plugin\dist\index.js'
if ((Test-Path $dshProfileDir) -and (Test-Path $pluginEntry)) {
  $pluginDirNormalized = (Join-Path $root 'packages\dsh-bridge-plugin').Replace('\', '/')
  $existing = if (Test-Path $dshPatchFile) { Get-Content $dshPatchFile -Raw -Encoding UTF8 } else { '' }
  if ($existing -notmatch 'dsh-bridge-plugin') {
    if (Test-Path $dshPatchFile) {
      Copy-Item -Force $dshPatchFile "$dshPatchFile.agent-bridge.bak"
    }
    $snippet = "`n  $pluginDirNormalized`:`n    hubUrl: ws://127.0.0.1:$Port/ws/v1/adapter`n    agentId: deepseek-harness`n    displayName: DeepSeek Harness`n"
    if ($existing -match '(?m)^plugins:\s*$') {
      $updated = $existing.TrimEnd() + $snippet
    } else {
      # DSH 0.2 and 0.3 load a list of Cordis patches. Preserve other entries.
      $content = ($existing -replace '(?m)^[ \t]*#.*$', '').Trim()
      $prior = $existing.TrimEnd()
      if ($content -match '^\[\s*\]$') {
        $prior = ($existing -replace '(?m)^[ \t]*\[[ \t]*\][ \t]*\r?$', '').TrimEnd()
      } elseif ($content -and $content -notmatch '^-\s') {
        throw "无法识别 DSH 配置格式，已保留原文件: $dshPatchFile"
      }
      $entry = $pluginEntry.Replace('\', '/').Replace("'", "''")
      $updated = $prior + @"

- insert:
    - id: agent-bridge-dsh
      name: '$entry'
      config:
        hubUrl: ws://127.0.0.1:$Port/ws/v1/adapter
"@
    }
    Set-Content -Path $dshPatchFile -Value $updated -Encoding UTF8
    Write-Host "[2/4] 已自动注册 DeepSeek Harness 桌面端插件" -ForegroundColor Green
  } else {
    # Upgrade only the existing RoamAgent plugin path, leaving unrelated entries alone.
    $pattern = '(?m)^([ \t]*name:[ \t]*[''"]?)[a-zA-Z]:[\\/][^''"\r\n]*[\\/]packages[\\/]dsh-bridge-plugin[\\/]dist[\\/]index\.js([''"]?[ \t]*\r?)$'
    $updated = [regex]::Replace($existing, $pattern, { param($m) $m.Groups[1].Value + $pluginEntry.Replace('\','/') + $m.Groups[2].Value })
    if ($updated -cne $existing) {
      Copy-Item -LiteralPath $dshPatchFile -Destination "$dshPatchFile.agent-bridge.bak" -Force
      [IO.File]::WriteAllText($dshPatchFile, $updated, [Text.UTF8Encoding]::new($false))
    }
    Write-Host "[2/4] 已保留 DeepSeek Harness 插件配置" -ForegroundColor Green
  }
} else {
  Write-Host "[2/4] 未检测到 DeepSeek Harness 配置目录（Codex / Antigravity 无需插件，已原生支持）" -ForegroundColor DarkGray
}

# 3. Register Windows logon silent autostart (HKCU Run, no UAC needed)
$runKey = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run'
$cmdVal = "wscript.exe `"$silentVbs`""
Set-ItemProperty -Path $runKey -Name 'AgentBridgeHub' -Value $cmdVal
Write-Host "[3/4] 已配置 Windows 开机静默自启 (HKCU\...\Run\AgentBridgeHub)" -ForegroundColor Green

if (Test-Path -LiteralPath (Join-Path $root 'release.json')) {
  try {
    & (Join-Path $root 'scripts\update-windows.ps1') -Register
    Write-Host '已启用登录时和每 30 分钟自动检查 Windows 更新。'
  } catch {
    Write-Warning "无法配置自动更新，仍可手动安装新版：$($_.Exception.Message)"
  }
}

# Create clickable shortcut to open pairing QR page
$urlShortcut = Join-Path $root '打开扫码配对页.url'
Set-Content -Path $urlShortcut -Value "[InternetShortcut]`r`nURL=http://127.0.0.1:$Port/pair`r`n" -Encoding ASCII

# 4. Windows Firewall rule for LAN Wi-Fi access (requires admin)
$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if ($isAdmin) {
  $existingRule = Get-NetFirewallRule -DisplayName 'AgentBridge Hub (TCP 19527)' -ErrorAction SilentlyContinue
  if (-not $existingRule) {
    New-NetFirewallRule -DisplayName 'AgentBridge Hub (TCP 19527)' -Direction Inbound -Protocol TCP -LocalPort $Port -Action Allow | Out-Null
  }
  Write-Host "[4/4] 已放行 Windows 防火墙 TCP $Port 端口（支持局域网 Wi-Fi 直连）" -ForegroundColor Green
} else {
  Write-Host "[4/4] 提示：若需同一 Wi-Fi 局域网免 USB 直连，可右键管理员 PowerShell 执行一次：" -ForegroundColor Yellow
  Write-Host "      New-NetFirewallRule -DisplayName 'AgentBridge Hub (TCP $Port)' -Direction Inbound -Protocol TCP -LocalPort $Port -Action Allow" -ForegroundColor White
}

if (-not $NoStart) {
  $running = Get-Process agent-bridge-hub -ErrorAction SilentlyContinue
  if ($running) {
    Write-Host "检测到旧版 AgentBridge Rust Hub 正在运行，正在重启更新..." -ForegroundColor Yellow
    $running | Stop-Process -Force
    Start-Sleep -Milliseconds 700
  }
  $launch = Invoke-CimMethod -ClassName Win32_Process -MethodName Create -Arguments @{
    CommandLine = "wscript.exe `"$silentVbs`""
  }
  if ($launch.ReturnValue -ne 0) { throw "Hub 启动失败，WMI 返回 $($launch.ReturnValue)" }
  for ($i = 0; $i -lt 15; $i++) {
    Start-Sleep -Seconds 1
    try {
      $h = Invoke-RestMethod -TimeoutSec 2 "http://127.0.0.1:$Port/api/v1/health"
      if ($h.publicUrl) {
        Write-Host "无线外网穿透已就绪: $($h.publicUrl)" -ForegroundColor Green
        break
      }
    } catch {}
  }
  Write-Host "已在后台静默启动 AgentBridge Rust Hub。" -ForegroundColor Green
}

Write-Host "`n安装完成！配对二维码页: http://127.0.0.1:$Port/pair" -ForegroundColor Cyan
