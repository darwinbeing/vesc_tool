# Run-time check of the Windows package: the app has to start and find the map
# service of the log viewer (geoservices plugins) and the SQLite driver of
# QtQuick.LocalStorage. It runs with the normal windows platform plugin, so on
# a runner without a GPU Qt Quick renders through the shipped opengl32sw.dll,
# as on virtual machines.
#
# Usage: check_windows.ps1 -Exe <exe to start> -AppName <process name of the app>
#   -Exe is vesc_tool_<version>.exe of the package folder, or the single-file
#   vesc_tool_<version>_win64.exe, which unpacks the package and starts it.
param(
    [Parameter(Mandatory = $true)][string]$Exe,
    [Parameter(Mandatory = $true)][string]$AppName
)
$ErrorActionPreference = "Stop"

# Only what the package contains: without the runner's Qt on the PATH and
# without the Qt variables that install-qt-action sets.
$qtRoot = $env:QT_ROOT_DIR
$env:PATH = ($env:PATH -split ';' | Where-Object {
    $_ -and -not ($qtRoot -and $_.StartsWith($qtRoot, [StringComparison]::OrdinalIgnoreCase)) -and ($_ -notmatch '\\Qt\\')
}) -join ';'
foreach ($v in 'QT_PLUGIN_PATH', 'QML2_IMPORT_PATH', 'QML_IMPORT_PATH', 'QT_QPA_PLATFORM_PLUGIN_PATH', 'QT_QPA_PLATFORM') {
    Remove-Item "Env:$v" -ErrorAction SilentlyContinue
}

$exePath = (Resolve-Path $Exe).Path
$probe = Join-Path $PSScriptRoot 'package_probe.qml'
# A GUI application has no console: the app writes its messages to this file.
$log = Join-Path ([IO.Path]::GetTempPath()) ("vt-probe-" + [guid]::NewGuid().ToString() + ".log")
Write-Host "Starting $exePath"
$p = Start-Process -FilePath $exePath -ArgumentList @('--debugOutFile', $log, '--loadQml', $probe) -PassThru

$done = $false
for ($i = 0; $i -lt 120; $i++) {
    if ((Test-Path $log) -and (Select-String -Path $log -Pattern 'PROBE done' -Quiet)) { $done = $true; break }
    if ($p.HasExited -and -not (Get-Process -Name $AppName -ErrorAction SilentlyContinue)) { break }
    Start-Sleep -Seconds 1
}
Get-Process -Name $AppName -ErrorAction SilentlyContinue | Stop-Process -Force
if (-not $p.HasExited) { $p.WaitForExit(30000) | Out-Null }

$text = if (Test-Path $log) { Get-Content $log -Raw } else { "" }
$text -split "`n" | Where-Object { $_ -match 'PROBE' } | ForEach-Object { Write-Host $_ }
$ok = $done
if ($text -notmatch 'PROBE geoservices=.*osm') { Write-Host "::error::the map service (osm) is not available"; $ok = $false }
if ($text -notmatch 'PROBE localstorage=ok') { Write-Host "::error::QtQuick.LocalStorage does not work"; $ok = $false }
if (-not $ok) {
    Write-Host "--- app messages:"
    Write-Host $text
    exit 1
}
Write-Host "Run-time check passed: $Exe"
# An explicit exit code: without one a script leaves $LASTEXITCODE unset, and
# the workflow's "if ($LASTEXITCODE -ne 0) { exit ... }" ended the step early.
exit 0
