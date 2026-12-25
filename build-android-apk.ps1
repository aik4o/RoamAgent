$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $MyInvocation.MyCommand.Path

$env:JAVA_HOME = 'C:\Scoop\apps\temurin21-jdk\current'
$env:ANDROID_HOME = 'C:\Scoop\apps\android-clt\current'
$env:GRADLE_USER_HOME = 'E:\.gradle'
$env:TEMP = 'E:\.tmp-build'
$env:TMP = 'E:\.tmp-build'
$env:PATH = "$env:JAVA_HOME\bin;$env:ANDROID_HOME\cmdline-tools\latest\bin;$env:ANDROID_HOME\platform-tools;$env:PATH"

New-Item -ItemType Directory -Force -Path $env:GRADLE_USER_HOME, $env:TEMP | Out-Null

# Map Chinese workspace path to a temporary ASCII drive letter so Flutter's gen_snapshot/impellerc work cleanly
$drive = 'W:'
subst $drive /D 2>$null
subst $drive $root
try {
  Set-Location "$drive\apps\android"
  flutter pub get --suppress-analytics
  flutter build apk --release --suppress-analytics
  if ($LASTEXITCODE -ne 0) { throw "APK build failed with exit code $LASTEXITCODE" }
  New-Item -ItemType Directory -Force -Path "$drive\dist" | Out-Null
  Copy-Item -Force "$drive\apps\android\build\app\outputs\flutter-apk\app-release.apk" "$drive\dist\AgentBridge-android.apk"
  Write-Host "编译成功: $root\dist\AgentBridge-android.apk" -ForegroundColor Green
} finally {
  Set-Location $root
  subst $drive /D 2>$null
}
