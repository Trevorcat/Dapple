# Dot-source from any directory: . E:\projects\Dapple\scripts\env.ps1
# All changes apply only to the current PowerShell session.
$dappleRoot = Split-Path $PSScriptRoot -Parent
$env:FLUTTER_ROOT = Join-Path $dappleRoot 'tools\flutter'
$env:PUB_CACHE = Join-Path $dappleRoot 'tools\pub-cache'
$env:GRADLE_USER_HOME = Join-Path $dappleRoot 'tools\gradle-home'

if (-not $env:ANDROID_HOME) {
    $env:ANDROID_HOME = Join-Path $env:LOCALAPPDATA 'Android\Sdk'
}
$env:ANDROID_SDK_ROOT = $env:ANDROID_HOME
if (-not $env:JAVA_HOME) {
    $env:JAVA_HOME = 'C:\Program Files\Android\Android Studio\jbr'
}

foreach ($dappleRequired in @(
    "$env:FLUTTER_ROOT\bin\flutter.bat",
    "$env:ANDROID_HOME\platform-tools\adb.exe",
    "$env:JAVA_HOME\bin\javac.exe"
)) {
    if (-not (Test-Path -LiteralPath $dappleRequired)) {
        throw "Missing build tool: $dappleRequired"
    }
}

# Prefer one adb installation to avoid server/version conflicts during debugging.
$dapplePathEntries = $env:Path -split ';' | Where-Object {
    $_ -and -not (Test-Path -LiteralPath (Join-Path $_ 'adb.exe'))
}
$env:Path = "$env:FLUTTER_ROOT\bin;$env:ANDROID_HOME\platform-tools;$env:JAVA_HOME\bin;$env:ANDROID_HOME\ndk\28.2.13676358\shader-tools\windows-x86_64;$env:ANDROID_HOME\cmake\3.31.6\bin;" + ($dapplePathEntries -join ';')
