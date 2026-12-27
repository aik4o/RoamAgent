"""Execute the real PowerShell updater against a disposable install and mocked OS endpoints."""
import json
import os
import shutil
import subprocess
import tempfile
import zipfile
from pathlib import Path

SIM = r"""
$ErrorActionPreference = 'Stop'
Import-Module "$PSHOME\Modules\Microsoft.PowerShell.Utility"
$case = $env:TEST_CASE
$base = $env:TEST_ROOT
$env:LOCALAPPDATA = $base
$env:USERPROFILE = $base
$env:TEMP = $base
$old = Join-Path $base 'old'
$global:running = $old
$global:configured = 'wscript.exe "' + (Join-Path $old 'start-hub-silent.vbs') + '"'
$global:starts = 0
$global:registered = $false
$global:probes = 0
$zip = Join-Path $base 'package.zip'
$hash = (Get-FileHash -LiteralPath $zip).Hash
function Invoke-RestMethod($Uri) {
  if ($Uri -like 'https://api.github.com/*') {
    $tag = if ($case -eq 'older') { 'v0.1.98' } else { 'v0.1.115' }
    $name = 'AgentBridge-windows-hub.zip'
    $digest = if ($case -eq 'corrupt') { '0'*64 } else { $hash }
    return @{tag_name=$tag;assets=@(@{name=$name;digest="sha256:$digest";browser_download_url="https://github.com/aik4o/RoamAgent/releases/download/$tag/$name"})}
  }
  if ($Uri -like '*/update-status') {
    $global:probes++
    return @{version='0.1.108';pid=424242;idle=($case -ne 'busy' -or $global:probes -eq 1)}
  }
  return @{ok=($case -ne 'rollback');hubVersion='0.1.115'}
}
function Invoke-WebRequest($OutFile) { Copy-Item -LiteralPath (Join-Path $env:TEST_ROOT 'package.zip') -Destination $OutFile }
function Get-ItemProperty { return @{AgentBridgeHub=$global:configured} }
function Set-ItemProperty($Value) { $global:configured=$Value }
function Get-CimInstance {
  if ($global:running) { return @{ExecutablePath=(Join-Path $global:running 'dist\agent-bridge-hub.exe');ProcessId=424242} }
}
function Stop-Process($Id) { if ($Id -ne 424242) {throw 'wrong PID'}; $global:running=$null }
function Start-Sleep {}
function Invoke-CimMethod($Arguments) {
  if ($Arguments.CommandLine -notmatch '^wscript.exe "(.+)\\start-hub-silent.vbs"$') {throw 'not a WMI VBS launch'}
  $global:running=$Matches[1]
  $global:starts++
  return @{ReturnValue=0}
}
function New-ScheduledTaskPrincipal { return 'principal' }
function New-ScheduledTaskAction { return 'action' }
function New-ScheduledTaskTrigger { return 'trigger' }
function New-ScheduledTaskSettingsSet { return 'options' }
function Register-ScheduledTask { $global:registered=$true }
$failure=$null
try { & (Join-Path $old 'scripts\update-windows.ps1') } catch { $failure=$_.Exception.Message }
if ($case -eq 'corrupt') {
  if ($failure -notlike '*checksum mismatch*') {throw "bad checksum test: $failure"}
} elseif ($case -eq 'rollback') {
  if ($failure -notlike '*health check*') {throw "bad rollback test: $failure"}
} elseif ($failure) { throw $failure }
$expected = @{older=0;busy=0;corrupt=0;rollback=2;upgrade=1}
if ($global:starts -ne $expected[$case]) {throw "wrong starts $global:starts ($case)"}
if (($case -eq 'upgrade') -ne $global:registered) {throw 'wrong task registration'}
if (($case -eq 'upgrade') -eq ($global:running -eq $old)) {throw 'wrong running version'}
if (!$global:configured.Contains($global:running)) {throw 'wrong logon version'}
$plugin = [IO.File]::ReadAllText((Join-Path $base '.dsh\profiles\desktop\cordis.patch.yml'))
if (!$plugin.Contains($global:running.Replace('\','/')) -or !$plugin.Contains('keep-other')) {throw 'DSH config mismatch'}
Write-Output "$case passed"
"""


def run(case):
    with tempfile.TemporaryDirectory(prefix='roam-upgrade-test-') as temp:
        # PowerShell expands short runner paths (RUNNER~1) when it loads the script.
        root = Path(temp).resolve()
        old = root / 'old'
        (old / 'scripts').mkdir(parents=True)
        shutil.copyfile('scripts/update-windows.ps1', old / 'scripts/update-windows.ps1')
        (old / 'release.json').write_text(json.dumps({'version': '0.1.108'}))
        profile = root / '.dsh/profiles/desktop'
        profile.mkdir(parents=True)
        (profile / 'cordis.patch.yml').write_text(f"keep-other\n{old.as_posix()}/packages/dsh-bridge-plugin/dist/index.js\n", encoding='utf8')
        with zipfile.ZipFile(root / 'package.zip', 'w') as z:
            z.writestr('release.json', json.dumps({'version': '0.1.115'}))
            for path in ['scripts/update-windows.ps1', 'dist/agent-bridge-hub.exe',
                         'packages/dsh-bridge-plugin/dist/index.js', 'start-hub-silent.vbs']:
                z.writestr(path, '')
        test = root / 'check.ps1'
        test.write_text(SIM, encoding='utf-8-sig')
        subprocess.run(['powershell.exe', '-NoProfile', '-NonInteractive', '-ExecutionPolicy',
                        'Bypass', '-File', str(test)], env=dict({k: v for k, v in os.environ.items() if k.upper() != 'PSMODULEPATH'},
                                                  TEST_CASE=case, TEST_ROOT=str(root)),
                       timeout=30, check=True)


if __name__ == '__main__':
    for scenario in ['older', 'corrupt', 'busy', 'rollback', 'upgrade']:
        run(scenario)
