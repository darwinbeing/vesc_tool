#Requires -Version 7.4
<#
==============================================================================
 VESC Tool Windows x64 Build, Package & Single-File EXE
 GitHub Actions: Windows-qt6 (release) and Build-qt6 (check, with -Tests)
==============================================================================

 Builds the Qt6 (CMake) source with the windows-release preset: Ninja and
 clang-cl for C and C++ (LispBM needs GNU C extensions that cl.exe lacks). The
 compiler is the clang-cl of Visual Studio's "C++ Clang tools for Windows"
 component, matched to its STL (clang 19 with Visual Studio 2022 17.14);
 upstream builds with LLVM 21.1.8. The MSVC environment has to use the Windows
 SDK Qt's binaries are built with (at the servicing build the runner has);
 upstream's xwin build uses 10.0.22621.

 The package is laid out as upstream's build_win64.sh makes it: a folder
 vesc_tool_<version>_win64 with vesc_tool_<version>.exe, made by windeployqt
 with its defaults (opengl32sw.dll and the vc_redist installer included),
 plus the VC++ runtime DLLs, SDL3, OpenSSL and the offscreen and minimal
 platform plugins. It is released as a zip and as upstream's NSIS single-file
 executable, which is then run on the runner (run-time check).

 Usage: build_windows.ps1 [-Tests] [-NoPackage]
   Run from the VESC Tool source directory after install-qt-action
   (QT_ROOT_DIR, with tools_opensslv3_x64 for the package) and
   ilammy/msvc-dev-cmd. -Tests also builds and runs the unit tests,
   -NoPackage stops after the build.
 Output: VESC_Tool-win-Qt6.zip, VESC_Tool-win-Qt6.exe
#>
param([switch]$Tests, [switch]$NoPackage)

$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true   # a program that fails stops the script
$ProgressPreference = 'SilentlyContinue'           # Invoke-WebRequest is slow with a progress bar

$RepoDir    = (Get-Location).Path
$AppVersion = (Select-String -Path CMakeLists.txt -Pattern '^set\(VT_VERSION ([^)]+)\)$').Matches[0].Groups[1].Value
$QtDir      = $env:QT_ROOT_DIR
$BuildDir   = Join-Path $RepoDir 'build\windows-release'
$ExeName    = "vesc_tool_$AppVersion.exe"          # as vesc_tool.pro names it
$DistName   = "vesc_tool_${AppVersion}_win64"
$DistDir    = Join-Path $RepoDir $DistName
$ZipFile    = Join-Path $RepoDir 'VESC_Tool-win-Qt6.zip'
$SingleExe  = Join-Path $RepoDir 'VESC_Tool-win-Qt6.exe'
$SdlVersion = '3.2.10'
$WorkDir    = Join-Path ($env:RUNNER_TEMP ?? [IO.Path]::GetTempPath()) "vesc_tool-build"
$SdlDir     = Join-Path $WorkDir "SDL3-$SdlVersion"
$Probe      = Join-Path $PSScriptRoot 'package_probe.qml'

# A log group per step; on failure the step is named in an error annotation.
$script:Step = ''
function Step([string]$Title) {
    if ($script:Step) { Write-Host '::endgroup::' }
    $script:Step = $Title
    if ($Title) { Write-Host "::group::=== $Title ===" }
}

trap {
    if ($script:Step) { Write-Host '::endgroup::' }
    Write-Host "::error::$($script:Step ? $script:Step : 'The build') failed: $_"
    Write-Host $_.ScriptStackTrace
    exit 1
}

# Starts an app with package_probe.qml, which has to find the map service of
# the log viewer (geoservices plugins) and the SQLite driver of
# QtQuick.LocalStorage. A GUI application has no console: the app writes its
# messages to a file.
function Invoke-RunTimeCheck([string]$Exe) {
    $log = Join-Path $WorkDir "probe-$([IO.Path]::GetFileNameWithoutExtension($Exe)).log"
    $appName = [IO.Path]::GetFileNameWithoutExtension($ExeName)
    Write-Host "Starting $Exe"
    $p = Start-Process -FilePath $Exe -ArgumentList '--debugOutFile', $log, '--loadQml', $Probe -PassThru
    $done = $false
    for ($i = 0; $i -lt 120; $i++) {
        if ((Test-Path $log) -and (Select-String -Path $log -Pattern 'PROBE done' -Quiet)) { $done = $true; break }
        if ($p.HasExited -and -not (Get-Process -Name $appName -ErrorAction SilentlyContinue)) { break }
        Start-Sleep -Seconds 1
    }
    Get-Process -Name $appName -ErrorAction SilentlyContinue | Stop-Process -Force
    if (-not $p.HasExited) { $p.WaitForExit(30000) | Out-Null }

    $text = (Test-Path $log) ? (Get-Content $log -Raw) : ''
    $text -split "`n" | Where-Object { $_ -match 'PROBE' } | ForEach-Object { Write-Host $_ }
    $problems = @()
    if (-not $done) { $problems += 'the probe did not finish' }
    if ($text -notmatch 'PROBE geoservices=.*osm') { $problems += 'the map service (osm) is not available' }
    if ($text -notmatch 'PROBE localstorage=ok') { $problems += 'QtQuick.LocalStorage does not work' }
    if ($problems) {
        Write-Host "--- app messages:`n$text"
        throw "Run-time check of $Exe failed: $($problems -join '; ')"
    }
    Write-Host "Run-time check passed: $Exe"
}

Step '1. Checking the Toolchain'
if (-not $QtDir) { throw 'QT_ROOT_DIR is not set: install Qt first' }
if (-not $env:VCToolsRedistDir) { throw 'No MSVC environment: run ilammy/msvc-dev-cmd first' }
Write-Host "VESC Tool $AppVersion, Qt: $QtDir, unit tests: $([bool]$Tests), package: $(-not $NoPackage)"
Remove-Item -Recurse -Force $WorkDir -ErrorAction SilentlyContinue
New-Item -ItemType Directory $WorkDir | Out-Null

# The MSVC environment has to use the Windows SDK version Qt's binaries are
# built with, read from the include paths their static libraries embed
# (Windows Kits\10\include\10.0.N.0). The servicing build (10.0.N.M) is the one
# the runner has; the registered builds are printed for the record.
$entryLib = Join-Path $QtDir 'lib\Qt6EntryPoint.lib'
$text = [Text.Encoding]::Latin1.GetString([IO.File]::ReadAllBytes($entryLib))
$qtSdk = @([regex]::Matches($text, '(?i)Windows Kits\\10\\include\\(10\.0\.\d+\.0)\\') |
    ForEach-Object { $_.Groups[1].Value } | Sort-Object -Unique)
$usedSdk = "$env:WindowsSDKVersion".TrimEnd('\')
Write-Host "Qt's binaries: Windows SDK $($qtSdk -join ', '); MSVC environment: Windows SDK $usedSdk"
if ($qtSdk.Count -ne 1) { throw "Expected one Windows SDK in $entryLib" }
if ($usedSdk -ne $qtSdk[0]) {
    throw "The MSVC environment uses Windows SDK $usedSdk, but Qt's binaries are built with $($qtSdk[0]): set msvc-dev-cmd's sdk to $($qtSdk[0])"
}
Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*',
                 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*' -ErrorAction SilentlyContinue |
    Where-Object { $_.DisplayName -like 'Windows Software Development Kit*' -and
                   $_.DisplayName -match "\b10\.0\.$($usedSdk.Split('.')[2])\.\d+\b" } |
    ForEach-Object { Write-Host "Registered: $($_.DisplayName)" }

# Visual Studio's clang-cl, not the image's standalone LLVM in C:\Program Files\LLVM.
$vswhere = "${env:ProgramFiles(x86)}\Microsoft Visual Studio\Installer\vswhere.exe"
$vs = & $vswhere -latest -products * -requires Microsoft.VisualStudio.Component.VC.Llvm.Clang -property installationPath
if (-not $vs) { throw 'No Visual Studio with the C++ Clang tools component' }
$llvmBin = Join-Path $vs 'VC\Tools\Llvm\x64\bin'
$env:PATH = "$llvmBin;$env:PATH"
$clang = (Get-Command clang-cl).Source
if ($clang -ne (Join-Path $llvmBin 'clang-cl.exe')) { throw "clang-cl on the PATH is $clang, not Visual Studio's" }
& $clang --version

Step "2. Installing SDL3 $SdlVersion"
# The official VC development release (SDL3Config.cmake and SDL3.dll).
$sdlZip = Join-Path $WorkDir 'sdl3.zip'
Invoke-WebRequest "https://github.com/libsdl-org/SDL/releases/download/release-$SdlVersion/SDL3-devel-$SdlVersion-VC.zip" -OutFile $sdlZip
Expand-Archive $sdlZip -DestinationPath $WorkDir
if (-not (Test-Path "$SdlDir\lib\x64\SDL3.dll")) { throw "No SDL3.dll in $SdlDir" }

Step "3. Configuring & Building VESC Tool $AppVersion"
# The documentation, examples and packages, as upstream's build_win64.sh gets
# them. CMake builds them in when they are there; without them the app has to
# download them.
# Git's own bash (the one on the PATH can be WSL's) runs the scripts, without the
# carriage returns that a checkout on Windows gives them.
foreach ($script in 'update_documentation.sh', 'update_packages.sh') {
    if (Test-Path $script) {
        & "$env:ProgramFiles\Git\bin\bash.exe" -c 'sed -i ''s/\r$//'' $0 && bash $0' $script
    }
}
cmake --preset windows-release "-DCMAKE_PREFIX_PATH=$QtDir;$SdlDir" "-DVT_BUILD_TESTS=$($Tests ? 'ON' : 'OFF')"
Select-String -Path "$BuildDir\CMakeCache.txt" -Pattern '^CMAKE_(C_COMPILER|LINKER|AR|MT|RC_COMPILER):' |
    ForEach-Object { Write-Host $_.Line }
cmake --build --preset windows-release

Step '4. Unit Tests'
if ($Tests) { ctest --test-dir $BuildDir --output-on-failure } else { Write-Host 'Skipped (no -Tests)' }

if ($NoPackage) {
    Step ''
    Write-Host "=== Done: $BuildDir\$ExeName (no package) ==="
    exit 0
}

Step "5. Packaging $DistName"
Remove-Item -Recurse -Force $DistDir -ErrorAction SilentlyContinue
New-Item -ItemType Directory $DistDir | Out-Null
$exe = Join-Path $DistDir $ExeName
Copy-Item (Join-Path $BuildDir $ExeName) $exe
# windeployqt scans the whole source tree for QML imports (the desktop UI loads
# QML from mobile/ and res/), including a generated file that imports every
# module of the QML trees upstream ships whole: QML loaded at run time (device
# packages, scripts) may import any of them.
python (Join-Path $PSScriptRoot 'qml_import_all.py') "$QtDir\qml" "$RepoDir\build\qml-deploy\AllQtModules.qml"
& "$QtDir\bin\windeployqt.exe" --qmldir $RepoDir $exe
# The VC++ runtime next to the executable, as upstream's build_win64.sh does, so
# that the app also starts where the runtime is not installed.
$crt = Get-ChildItem "$env:VCToolsRedistDir\x64" -Directory -Filter 'Microsoft.VC*.CRT' | Select-Object -First 1
if (-not $crt) { throw "No VC++ runtime under $env:VCToolsRedistDir" }
Copy-Item "$($crt.FullName)\*.dll" $DistDir
Copy-Item "$SdlDir\lib\x64\SDL3.dll" $DistDir
# OpenSSL, as upstream ships it: Qt's OpenSSL TLS backend and the OpenSSL 3
# DLLs. Qt prefers OpenSSL over Schannel when both are there, so TLS goes
# through OpenSSL like upstream's. windeployqt leaves both out.
$ssl = Get-ChildItem (Join-Path $QtDir '..\..\Tools') -Recurse -Filter 'libssl-3-x64.dll' | Select-Object -First 1
if (-not $ssl) { throw "No OpenSSL 3 under Qt's Tools directory" }
Copy-Item (Join-Path $ssl.DirectoryName 'libssl-3-x64.dll'), (Join-Path $ssl.DirectoryName 'libcrypto-3-x64.dll') $DistDir
Copy-Item "$QtDir\plugins\tls\qopensslbackend.dll" "$DistDir\tls"
# The offscreen and minimal platform plugins, which upstream ships (it copies
# the whole platforms directory) and windeployqt leaves out.
Copy-Item "$QtDir\plugins\platforms\qoffscreen.dll", "$QtDir\plugins\platforms\qminimal.dll" "$DistDir\platforms"
$missing = @(
    $ExeName, 'vcruntime140.dll', 'msvcp140.dll', 'SDL3.dll', 'Qt6Core.dll', 'opengl32sw.dll',
    'libssl-3-x64.dll', 'libcrypto-3-x64.dll', 'tls\qopensslbackend.dll',
    'platforms\qwindows.dll', 'platforms\qoffscreen.dll', 'platforms\qminimal.dll',
    'geoservices\qtgeoservices_osm.dll', 'iconengines\qsvgicon.dll',
    'renderers\rhirenderer.dll', 'canbus\qtpeakcanbus.dll',
    'qml\QtQuick\qmldir', 'qml\QtLocation\qmldir', 'qml\Qt3D\Core\qmldir',
    'qml\QtQuick\Particles\qmldir', 'qml\QtQuick\LocalStorage\qmldir',
    'qml\QtQml\XmlListModel\qmldir', 'qml\Qt\labs\settings\qmldir', 'qml\Qt3D\Animation\qmldir'
) | Where-Object { -not (Test-Path (Join-Path $DistDir $_)) }
if ($missing) { throw "The package lacks $($missing -join ', ')" }
Write-Host 'The package is complete'

Step '6. Creating the Zip Archive'
Remove-Item $ZipFile -ErrorAction SilentlyContinue
Compress-Archive -Path $DistDir -DestinationPath $ZipFile

Step '7. Building the Single-File Executable (NSIS)'
# As upstream's build_win64.sh builds it: the executable unpacks the package
# folder to %LOCALAPPDATA%\VESC_Tool_Portable_<build> on its first start (later
# starts reuse it; the copies of other builds are removed) and runs the app
# there with the given arguments. No installation, no administrator rights.
# Unsigned: upstream signs it with its own certificate.
$buildId = "$(git rev-parse --short HEAD)-$([DateTimeOffset]::UtcNow.ToUnixTimeSeconds())"
$marker = Join-Path $WorkDir 'ready.marker'
Set-Content -Path $marker -Value $buildId
$nsi = Join-Path $WorkDir 'portable.nsi'
Set-Content -Path $nsi -Encoding utf8 -Value @'
Unicode True
!include "FileFunc.nsh"

Name "VESC Tool ${VT_VERSION}"
OutFile "${VT_OUTFILE}"
RequestExecutionLevel user
SilentInstall silent
SetCompressor /SOLID lzma
Icon "${VT_ICON}"

Function .onInit
  InitPluginsDir
FunctionEnd

Section "Run"
  StrCpy $INSTDIR "$LOCALAPPDATA\VESC_Tool_Portable_${VT_BUILD_ID}"

  IfFileExists "$INSTDIR\.ready" launch_app

  ; Clean up incomplete extraction of this build or any older cached builds
  RMDir /r "$INSTDIR"
  FindFirst $0 $1 "$LOCALAPPDATA\VESC_Tool_Portable*"
  loop_cleanup:
    StrCmp $1 "" done_cleanup
    RMDir /r "$LOCALAPPDATA\$1"
    FindNext $0 $1
    Goto loop_cleanup
  done_cleanup:
  FindClose $0

  CreateDirectory "$INSTDIR"
  SetOutPath "$INSTDIR"
  File /r "${VT_DIST}\*.*"
  File "/oname=$INSTDIR\.ready" "${VT_MARKER}"

  launch_app:
    SetOutPath "$INSTDIR"
    ${GetParameters} $R0
    ExecWait '"$INSTDIR\${VT_EXE}" $R0'
SectionEnd
'@
$makensis = (Get-Command makensis -ErrorAction SilentlyContinue).Source ?? "${env:ProgramFiles(x86)}\NSIS\makensis.exe"
& $makensis -V2 "-DVT_VERSION=$AppVersion" "-DVT_OUTFILE=$SingleExe" "-DVT_ICON=$RepoDir\res\vesc.ico" `
    "-DVT_BUILD_ID=$buildId" "-DVT_DIST=$DistDir" "-DVT_MARKER=$marker" "-DVT_EXE=$ExeName" $nsi
Get-Item $SingleExe | Format-List Name, Length

Step '8. Run-time Check'
# Only what the package contains: without the runner's Qt on the PATH and
# without the Qt variables that install-qt-action sets. On a runner without a
# GPU Qt Quick renders through the shipped opengl32sw.dll, as on virtual machines.
$env:PATH = ($env:PATH -split ';' | Where-Object {
    $_ -and -not $_.StartsWith($QtDir, [StringComparison]::OrdinalIgnoreCase) -and $_ -notmatch '\\Qt\\'
}) -join ';'
foreach ($v in 'QT_PLUGIN_PATH', 'QML2_IMPORT_PATH', 'QML_IMPORT_PATH', 'QT_QPA_PLATFORM_PLUGIN_PATH', 'QT_QPA_PLATFORM') {
    Remove-Item "env:$v" -ErrorAction SilentlyContinue
}
Invoke-RunTimeCheck $exe
Invoke-RunTimeCheck $SingleExe
$unpacked = Get-ChildItem $env:LOCALAPPDATA -Directory -Filter 'VESC_Tool_Portable_*' | Select-Object -First 1
if (-not $unpacked -or -not (Test-Path (Join-Path $unpacked.FullName '.ready'))) {
    throw 'The single-file executable did not unpack to %LOCALAPPDATA%'
}
Write-Host "Unpacked to $($unpacked.FullName)"

Step ''
Write-Host "=== Done: $ZipFile, $SingleExe ==="
exit 0
