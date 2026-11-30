#-----------------------------------------------------------------------------
#
#  Copyright (c) 2019, LI Tao
#  All rights reserved.
#
#  Redistribution and use in source and binary forms, with or without
#  modification, are permitted provided that the following conditions are met:
#
#  1. Redistributions of source code must retain the above copyright notice,
#     this list of conditions and the following disclaimer.
#  2. Redistributions in binary form must reproduce the above copyright
#     notice, this list of conditions and the following disclaimer in the
#     documentation and/or other materials provided with the distribution.
#
#  THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS "AS IS"
#  AND ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED TO, THE
#  IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR PURPOSE
#  ARE DISCLAIMED. IN NO EVENT SHALL THE COPYRIGHT OWNER OR CONTRIBUTORS BE
#  LIABLE FOR ANY DIRECT, INDIRECT, INCIDENTAL, SPECIAL, EXEMPLARY, OR
#  CONSEQUENTIAL DAMAGES (INCLUDING, BUT NOT LIMITED TO, PROCUREMENT OF
#  SUBSTITUTE GOODS OR SERVICES; LOSS OF USE, DATA, OR PROFITS; OR BUSINESS
#  INTERRUPTION) HOWEVER CAUSED AND ON ANY THEORY OF LIABILITY, WHETHER IN
#  CONTRACT, STRICT LIABILITY, OR TORT (INCLUDING NEGLIGENCE OR OTHERWISE)
#  ARISING IN ANY WAY OUT OF THE USE OF THIS SOFTWARE, EVEN IF ADVISED OF
#  THE POSSIBILITY OF SUCH DAMAGE.
#
#-----------------------------------------------------------------------------

<#
 .SYNOPSIS

  Build a static version of Qt for Windows.

 .DESCRIPTION

  This scripts compiles and installs vesc tool. It assumes that a prebuilt
  Qt / MSVC environment is already installed, typically in C:\Qt. This prebuilt
  environment uses shared libraries.

  This script is typically run from the Windows Explorer.

  Requirements:
  - Windows 10
  - Set-ExecutionPolicy RemoteSigned -Scope CurrentUser
  - vs2019 C:\Program Files (x86)\Microsoft Visual Studio\2019\Professional
  - Qt C:\Qt\Qt5.12.3
  - 7-zip.
  - Open PowerShell Run "powershell.exe .\MSVC-build-vesc_tool-release.ps1"
 .PARAMETER NumJobs

  The number of jobs to run jom.exe with. Use your # CPU cores or higher. Default 8.

 .PARAMETER MSVC

  Imports command prompt environment for this MSVC.  Default 2017

 .PARAMETER Arch

  Set to amd64/x64 to compile with MSVC 64-bit.  Default: x64

 .PARAMETER NoPause

  Do not wait for the user to press <enter> at end of execution. By default,
  execute a "pause" instruction at the end of execution, which is useful
  when the script was run from Windows Explorer.

 .PARAMETER CMake

  Build the Qt6 source (qt6-port, CMakeLists.txt) instead of the Qt5 qmake
  source: CMake + Ninja with clang-cl for C and C++, then windeployqt and
  SDL3.dll into VESC_Tool-win-Qt6.zip. clang-cl is required because LispBM
  (the Virtual ESC Lisp runtime) uses GNU C extensions that cl.exe cannot
  compile; upstream builds Windows with clang as well.

  Needs the MSVC environment (e.g. ilammy/msvc-dev-cmd), Qt in QT_ROOT_DIR
  or on the PATH, and SDL3 in SDL3_ROOT (also on CMAKE_PREFIX_PATH).
#>

[CmdletBinding()]
param(
    $NumJobs = 8,
    $MSVC = 2019,
    $Arch = "x64",
    [switch]$NoPause = $true,
    [switch]$CMake
)

# PowerShell execution policy.
Set-StrictMode -Version 3

#Import-Module Pscx

#-----------------------------------------------------------------------------
# Main code
#-----------------------------------------------------------------------------

function Main
{
    if ($CMake) {
        Build-VESCToolCMake
        Exit-Script
    }

    # Initialize Visual Studio environment

    $VTVer = Select-String -Path vesc_tool.pro -Pattern 'VT_VERSION\s=\s(.*)' | %{$_.Matches.Groups[1].value}

    # Set-VsVars $MSVC $Arch

    $VTInstallDir = "build\win"
    Write-Output "Install Location       : $VTInstallDir"
    Write-Output "VESC Tool Version      : $VTVer"

    Remove-Item -Force -Recurse $VTInstallDir\* -ErrorAction Ignore

    # Build-VESCTool original
    Build-VESCTool platinum
    # Build-VESCTool gold
    # Build-VESCTool silver
    # Build-VESCTool bronze
    # Build-VESCTool free

    Exit-Script
}

#-----------------------------------------------------------------------------
# A function to exit this script. The Message parameter is used on error.
#-----------------------------------------------------------------------------

function Exit-Script ([string]$Message = "")
{
    $Code = 0
    if ($Message -ne "") {
        Write-Output "ERROR: $Message"
        $Code = 1
    }
    if (-not $NoPause) {
        pause
    }
    exit $Code
}

#-----------------------------------------------------------------------------
# Silently create a directory.
#-----------------------------------------------------------------------------

function Create-Directory ([string]$Directory)
{
    [void] (New-Item -Path $Directory -ItemType "directory" -Force)
}

function Get-Batchfile ($file, $params)
{
    $cmd = "`"$file`" $params & set"
    cmd /c $cmd | Foreach-Object {
        $p, $v = $_.split('=')
        Set-Item -path env:$p -value $v
    }
}


function Set-VsVars($vsYear, $arch)
{
    $vstools = ""

    switch ($vsYear)
    {
        2017 { $vstools = "C:\Program Files (x86)\Microsoft Visual Studio\2017\Enterprise\VC\Auxiliary\Build\vcvarsall.bat" }
        2019 { $vstools = "C:\Program Files (x86)\Microsoft Visual Studio\2019\Enterprise\VC\Auxiliary\Build\vcvarsall.bat" }
    }

    #$batchFile = [System.IO.Path]::Combine($vstools, "vsvars32.bat")

    if (-not (Test-Path $vstools)) {
        Exit-Script "Visual Studio environment could not be found."
    }

    Get-Batchfile -file $vstools -params $arch


    Write-Host -ForegroundColor 'Yellow' "VsVars has been loaded from: $vstools ($arch)"
}

function Build-VESCTool ([string]$type)
{
    # qmake -config release -tp vc "CONFIG+=release_win build_$type" -o $VTInstallDir\vesc_tool.vcxproj

    qmake -config release "CONFIG+= release_win build_$type"
    jom clean
    jom -j $NumJobs

    # msbuild $VTInstallDir\vesc_tool.vcxproj /Zm:1000 /t:Build /p:Configuration=Release
    Remove-Item -Path $VTInstallDir\obj -Force -Recurse -ErrorAction Ignore

    Push-Location $VTInstallDir
    $DeployDir="vesc_tool_" + $type + "-win"
    $ZipFile=$DeployDir + ".zip"
    # Create-Directory $DeployDir

    $VTApp = "vesc_tool_" + ${VTVer} + ".exe"
    windeployqt $VTApp -qmldir=. --dir $DeployDir
    Move-Item $VTApp $DeployDir
    Compress-Archive $DeployDir -DestinationPath $ZipFile

    Remove-Item * -Exclude *.zip -Recurse -ErrorAction Ignore
    # Remove-Item * -Include *.exe, *.dll -Exclude *.zip -Recurse -ErrorAction Ignore
    Pop-Location
}

#-----------------------------------------------------------------------------
# Run a native command and stop the script if it fails.
#-----------------------------------------------------------------------------

function Invoke-Checked ([string]$Exe, [string[]]$Arguments = @())
{
    Write-Output "> $Exe $($Arguments -join ' ')"
    & $Exe @Arguments
    if ($LASTEXITCODE -ne 0) {
        Exit-Script "'$Exe' failed with exit code $LASTEXITCODE"
    }
}

#-----------------------------------------------------------------------------
# Locate clang-cl: the one that ships with Visual Studio ("C++ Clang tools for
# Windows", matched to its STL) first, then a standalone LLVM install.
#-----------------------------------------------------------------------------

function Find-ClangCl
{
    $candidates = @()
    $vswhere = ""
    if (${env:ProgramFiles(x86)}) {
        $vswhere = Join-Path ${env:ProgramFiles(x86)} "Microsoft Visual Studio\Installer\vswhere.exe"
    }
    if ($vswhere -and (Test-Path $vswhere)) {
        $vs = & $vswhere -latest -products * `
            -requires Microsoft.VisualStudio.Component.VC.Llvm.Clang -property installationPath
        if ($vs) { $candidates += Join-Path $vs "VC\Tools\Llvm\x64\bin\clang-cl.exe" }
    }
    $candidates += Join-Path $env:ProgramFiles "LLVM\bin\clang-cl.exe"

    $clangCl = $candidates | Where-Object { Test-Path $_ } | Select-Object -First 1
    if (-not $clangCl) {
        Exit-Script ("clang-cl not found (tried: $($candidates -join ', ')). Install the " +
                     "Visual Studio component 'C++ Clang tools for Windows' or LLVM.")
    }
    return $clangCl
}

#-----------------------------------------------------------------------------
# Qt6 build (qt6-port): CMake + Ninja + clang-cl, packaged with windeployqt.
#-----------------------------------------------------------------------------

function Build-VESCToolCMake
{
    if (-not (Test-Path CMakeLists.txt)) {
        Exit-Script "-CMake needs the CMake source (CMakeLists.txt) in the current directory."
    }
    if (-not $env:VCToolsInstallDir) {
        Exit-Script "The MSVC environment is not set up (VCToolsInstallDir is empty)."
    }
    if (-not $env:SDL3_ROOT) {
        Exit-Script "SDL3_ROOT is not set."
    }

    $VTVer = Select-String -Path CMakeLists.txt -Pattern 'set\(VT_VERSION\s+([0-9.]+)\)' |
        Select-Object -First 1 | ForEach-Object { $_.Matches.Groups[1].Value }
    $BuildDir = "build"
    $Stage = "VESC_Tool-win-Qt6"
    $ZipFile = "$Stage.zip"

    Write-Output "VESC Tool Version      : $VTVer"
    Write-Output "Build Directory        : $BuildDir"

    $ClangCl = Find-ClangCl
    Invoke-Checked $ClangCl @("--version")
    $ClangCl = $ClangCl -replace '\\', '/'

    # SDL3 is found through the CMAKE_PREFIX_PATH environment variable.
    $configure = @(
        "-S", ".", "-B", $BuildDir, "-G", "Ninja",
        "-DCMAKE_BUILD_TYPE=Release",
        "-DCMAKE_C_COMPILER=$ClangCl",
        "-DCMAKE_CXX_COMPILER=$ClangCl"
    )
    if ($env:QT_ROOT_DIR) {
        $configure += "-DCMAKE_PREFIX_PATH=$($env:QT_ROOT_DIR -replace '\\', '/')"
    }
    Invoke-Checked "cmake" $configure
    Invoke-Checked "cmake" @("--build", $BuildDir, "--parallel", "$NumJobs")

    # Package: the exe, the Qt runtime from windeployqt and SDL3.dll.
    Remove-Item -Force -Recurse $Stage, $ZipFile -ErrorAction Ignore
    Create-Directory $Stage
    $exe = Get-ChildItem -Path $BuildDir -Filter "vesc_tool*.exe" -Recurse | Select-Object -First 1
    if (-not $exe) {
        Exit-Script "No vesc_tool*.exe found in $BuildDir."
    }
    Copy-Item $exe.FullName (Join-Path $Stage "VESC_Tool.exe")

    $windeployqt = "windeployqt"
    if ($env:QT_ROOT_DIR) {
        $windeployqt = Join-Path $env:QT_ROOT_DIR "bin\windeployqt.exe"
    }
    Invoke-Checked $windeployqt @("--qmldir", "mobile", (Join-Path $Stage "VESC_Tool.exe"))
    Copy-Item (Join-Path $env:SDL3_ROOT "lib\x64\SDL3.dll") $Stage

    Compress-Archive -Path "$Stage\*" -DestinationPath $ZipFile
    Write-Output "Package                : $ZipFile"
}

#-----------------------------------------------------------------------------
# Execute main code.
#-----------------------------------------------------------------------------

. Main
