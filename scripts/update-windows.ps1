# Windows PowerShell 5.1. Run as the interactive user, never as SYSTEM.
[CmdletBinding()]
param([switch]$Register, [switch]$Unregister, [switch]$CheckOnly)

$ErrorActionPreference = 'Stop'
$task = 'RoamAgent-Update-' + [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
$root = Split-Path -Parent $PSScriptRoot
$runKey = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run'
$releases = 'https://github.com/aik4o/RoamAgent/releases'
$port = 19527

function Register-RoamUpdate([string]$ScriptFile) {
  $identity = [Security.Principal.WindowsIdentity]::GetCurrent().Name
  $principal = New-ScheduledTaskPrincipal -UserId $identity -LogonType Interactive -RunLevel Limited
  $action = New-ScheduledTaskAction -Execute "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe" -Argument ('-NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File "' + $ScriptFile + '"')
  $triggers = @(
    (New-ScheduledTaskTrigger -AtLogOn -User $identity)
    (New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(10) -RepetitionInterval (New-TimeSpan -Minutes 30))
  )
  $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable -MultipleInstances IgnoreNew -ExecutionTimeLimit (New-TimeSpan -Minutes 10)
  Register-ScheduledTask -TaskName $task -Principal $principal -Action $action -Trigger $triggers -Settings $settings -Force | Out-Null
}

function Start-RoamHub([string]$Folder) {
  $launch = Invoke-CimMethod -ClassName Win32_Process -MethodName Create -Arguments @{
    CommandLine = 'wscript.exe "' + (Join-Path $Folder 'start-hub-silent.vbs') + '"'
  }
  if ($launch.ReturnValue -ne 0) { throw 'Unable to start Hub via WMI' }
}

function Get-RoamStatus {
  Invoke-RestMethod -Uri "http://127.0.0.1:$port/api/v1/local/update-status" -TimeoutSec 12
}

function Get-RoamProcess([string]$Folder) {
  $exe = Join-Path $Folder 'dist\agent-bridge-hub.exe'
  Get-CimInstance Win32_Process -Filter "Name='agent-bridge-hub.exe'" | Where-Object { $_.ExecutablePath -eq $exe }
}

function Read-RoamVersion([string]$Folder) {
  $version = (Get-Content -Raw -Encoding UTF8 -LiteralPath (Join-Path $Folder 'release.json') | ConvertFrom-Json).version
  if ($version -notmatch '^0\.1\.[1-9][0-9]{0,7}$') { throw 'Invalid installed version' }
  return $version
}

if ($Unregister) {
  if (Get-ScheduledTask -TaskName $task -ErrorAction SilentlyContinue) {
    Unregister-ScheduledTask -TaskName $task -Confirm:$false
  }
  return
}
$local = Read-RoamVersion $root
if ($Register) {
  Register-RoamUpdate $PSCommandPath
  return
}
$ProgressPreference = 'SilentlyContinue'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
$response = Invoke-WebRequest -UseBasicParsing -Uri "$releases/latest/download/update.json" -TimeoutSec 30
$release = [Text.Encoding]::UTF8.GetString($response.RawContentStream.ToArray()) | ConvertFrom-Json
if ($release.tag -isnot [string] -or $release.tag -cnotmatch '^v(0\.1\.[1-9][0-9]{0,7})\z') { throw 'Not a stable release' }
$next = $Matches[1]
if ([version]$next -le [version]$local) { Write-Output "Installed $local, latest $next"; return }
$zipName = 'AgentBridge-windows-hub.zip'
$asset = $release.assets.$zipName
$url = "$releases/download/v$next/$zipName"
if ($asset.sha256 -isnot [string] -or $asset.sha256 -cnotmatch '^[a-f0-9]{64}\z' -or [long]$asset.size -le 0) {
  throw 'Missing verified Windows asset'
}
if ($CheckOnly) { Write-Output "Available $next for $local"; return }
$priorRun = (Get-ItemProperty -LiteralPath $runKey -Name AgentBridgeHub).AgentBridgeHub
if ($priorRun -ne ('wscript.exe "' + (Join-Path $root 'start-hub-silent.vbs') + '"')) { return }
$prior = @(Get-RoamProcess $root)
if ($prior.Count -ne 1) { return }
$status = Get-RoamStatus
if ($status.idle -ne $true -or $status.pid -ne $prior[0].ProcessId -or $status.version -ne $local) { return }

$base = Join-Path $env:LOCALAPPDATA 'Programs\RoamAgent'
$dest = Join-Path $base ("v$next-" + [guid]::NewGuid().ToString('N').Substring(0,8))
$zip = Join-Path $env:TEMP ([guid]::NewGuid().ToString('N') + '.zip')
try {
  Invoke-WebRequest -UseBasicParsing -Uri $url -OutFile $zip -TimeoutSec 180
  if ((Get-Item -LiteralPath $zip).Length -ne [long]$asset.size -or (Get-FileHash -LiteralPath $zip -Algorithm SHA256).Hash -ne $asset.sha256) {
    throw 'Windows archive checksum mismatch'
  }
  Add-Type -AssemblyName System.IO.Compression.FileSystem
  [IO.Compression.ZipFile]::ExtractToDirectory($zip, $dest)
} finally {
  if (Test-Path -LiteralPath $zip) { Remove-Item -LiteralPath $zip -Force }
}
if ((Read-RoamVersion $dest) -ne $next) { throw 'Package version does not match the tag' }
foreach ($file in @('start-hub-silent.vbs','dist\agent-bridge-hub.exe','packages\dsh-bridge-plugin\dist\index.js','scripts\update-windows.ps1')) {
  if (!(Test-Path -LiteralPath (Join-Path $dest $file) -PathType Leaf)) { throw 'Incomplete update' }
}

# Leave all pairing data, agent choices and unowned DSH entries untouched.
$patch = Join-Path $env:USERPROFILE '.dsh\profiles\desktop\cordis.patch.yml'
$before = $null
$after = $null
if (Test-Path -LiteralPath $patch) {
  $before = [IO.File]::ReadAllText($patch)
  $suffix = '/packages/dsh-bridge-plugin'
  $after = $before.Replace($root.Replace('\','/') + $suffix, $dest.Replace('\','/') + $suffix)
}
$status = Get-RoamStatus
if ($status.idle -ne $true -or $status.pid -ne $prior[0].ProcessId -or $status.version -ne $local) { return }
if ((Get-ItemProperty -LiteralPath $runKey -Name AgentBridgeHub).AgentBridgeHub -ne $priorRun) { return }
if ((Get-RoamProcess $root).ProcessId -ne $status.pid) { return }
$switched = $false
try {
  Stop-Process -Id $status.pid -ErrorAction Stop
  $switched = $true
  Start-Sleep -Milliseconds 800
  if ($before -cne $after) {
    if ([IO.File]::ReadAllText($patch) -cne $before) { throw 'DSH configuration changed during update' }
    [IO.File]::WriteAllText($patch, $after, [Text.UTF8Encoding]::new($false))
  }
  Start-RoamHub $dest
  $ok = $false
  for ($i=0; $i -lt 30; $i++) {
    Start-Sleep -Seconds 1
    try {
      $health = Invoke-RestMethod -Uri "http://127.0.0.1:$port/api/v1/health" -TimeoutSec 2
      if ($health.ok -and $health.hubVersion -eq $next -and (Get-RoamProcess $dest)) { $ok=$true; break }
    } catch {}
  }
  if (!$ok) { throw 'New Hub failed its health check' }
  Set-ItemProperty -LiteralPath $runKey -Name AgentBridgeHub -Value ('wscript.exe "' + (Join-Path $dest 'start-hub-silent.vbs') + '"')
  Set-Content -LiteralPath (Join-Path $dest '打开扫码配对页.url') -Value "[InternetShortcut]`r`nURL=http://127.0.0.1:$port/pair`r`n" -Encoding ASCII
  Register-RoamUpdate (Join-Path $dest 'scripts\update-windows.ps1')
} catch {
  if ($switched) {
    Get-RoamProcess $dest | ForEach-Object { Stop-Process -Id $_.ProcessId -ErrorAction SilentlyContinue }
    Set-ItemProperty -LiteralPath $runKey -Name AgentBridgeHub -Value $priorRun
    if ($before -cne $after -and [IO.File]::ReadAllText($patch) -ceq $after) {
      [IO.File]::WriteAllText($patch, $before, [Text.UTF8Encoding]::new($false))
    }
    Start-Sleep -Seconds 1
    if (!(Get-RoamProcess $root)) { Start-RoamHub $root }
  }
  throw
}
