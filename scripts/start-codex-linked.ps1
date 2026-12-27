$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$relay = Join-Path $root 'dist\roam-codex-link.exe'
$package = Get-AppxPackage -Name OpenAI.Codex | Where-Object PackageFamilyName -eq 'OpenAI.Codex_2p2nqsd0c76g0' | Select-Object -First 1
if (!$package) { throw '未找到当前用户安装的 Codex 桌面版。' }
$entry = (Get-AppxPackageManifest -Package $package).Package.Applications.Application |
  Where-Object Id -eq 'App' | Select-Object -First 1
if ($entry.Executable -notmatch '^app[\\/](Codex|ChatGPT)\.exe$') { throw '无法确认 Codex 桌面入口。' }
$app = Join-Path $package.InstallLocation ($entry.Executable -replace '/', '\')
$runtime = Join-Path $package.InstallLocation 'app\resources\codex.exe'
foreach ($file in @($relay, $app, $runtime)) {
  if (!(Test-Path -LiteralPath $file -PathType Leaf)) { throw "联动启动缺少文件 $file" }
}
if (Get-Process -Name Codex,ChatGPT -ErrorAction SilentlyContinue | Where-Object { $_.Path -eq $app }) {
  throw 'Codex 桌面已经打开。请在任务完成后自行退出 Codex，再使用联动启动。当前对话保持不变。'
}
if ($env:CODEX_APP_SERVER_WS_URL -or $env:CODEX_CLI_PATH) {
  throw '当前环境已自定义 Codex 服务或 CLI，本次没有更改该配置。'
}

$dir = Join-Path $env:USERPROFILE '.agent-bridge\codex-link'
if (!(Test-Path -LiteralPath $dir)) { $null = New-Item -ItemType Directory -Path $dir -Force }
if ((Get-Item -LiteralPath $dir).Attributes -band [IO.FileAttributes]::ReparsePoint) {
  throw '联动目录不能是链接。'
}
$me = [Security.Principal.WindowsIdentity]::GetCurrent().User
$acl = [Security.AccessControl.DirectorySecurity]::new()
$acl.SetAccessRuleProtection($true, $false)
$acl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new($me, 'FullControl', 'ContainerInherit,ObjectInherit', 'None', 'Allow'))
Set-Acl -LiteralPath $dir -AclObject $acl

# Only the desktop instance launched here receives these overrides.
$start = [Diagnostics.ProcessStartInfo]::new($app)
$start.UseShellExecute = $false
$start.WorkingDirectory = Split-Path -Parent $app
$start.EnvironmentVariables['CODEX_CLI_PATH'] = $relay
$start.EnvironmentVariables['ROAM_CODEX_RUNTIME'] = $runtime
$null = [Diagnostics.Process]::Start($start)
Write-Host '正在等待 Codex 与 RoamAgent 联动，请在桌面里打开 Codex。'
for ($attempt = 0; $attempt -lt 30; $attempt++) {
  Start-Sleep -Seconds 1
  $peers = Get-CimInstance Win32_Process -Filter "Name='roam-codex-link.exe'"
  $desktopPeer = $peers | Where-Object { $_.ExecutablePath -eq $relay -and $_.CommandLine -notmatch ' --roam-client ' }
  $hubPeer = $peers | Where-Object { $_.CommandLine -match ' --roam-client ' }
  if ($desktopPeer -and $hubPeer -and (Test-Path -LiteralPath (Join-Path $dir 'active'))) {
    Write-Host 'Codex 联动已连接。'
    Start-Sleep -Seconds 2
    return
  }
}
throw '还未确认联动。请检查桌面登录、Hub 是否在线以及 Codex 桌面连接设置。如果有任务正在执行，Hub 将在空闲后重试。'
