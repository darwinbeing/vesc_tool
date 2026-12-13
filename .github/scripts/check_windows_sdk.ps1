# Checks that the MSVC environment uses the Windows SDK version Qt's binaries
# are built with, read from the include paths their static libraries embed
# (Windows Kits\10\include\10.0.N.0). Run after ilammy/msvc-dev-cmd. The
# servicing build (10.0.N.M) is the one the runner has; the registered builds
# are printed for the record.
$ErrorActionPreference = 'Stop'
if (-not $env:QT_ROOT_DIR) { throw 'QT_ROOT_DIR is not set: install Qt first' }
$lib = Join-Path $env:QT_ROOT_DIR 'lib\Qt6EntryPoint.lib'
$text = [Text.Encoding]::Latin1.GetString([IO.File]::ReadAllBytes($lib))
$qt = @([regex]::Matches($text, '(?i)Windows Kits\\10\\include\\(10\.0\.\d+\.0)\\') |
    ForEach-Object { $_.Groups[1].Value } | Sort-Object -Unique)
if ($qt.Count -ne 1) { throw "Expected one Windows SDK in $lib, found: $($qt -join ', ')" }
$used = "$env:WindowsSDKVersion".TrimEnd('\')
Write-Host "Qt's binaries: Windows SDK $($qt[0]); MSVC environment: Windows SDK $used"
if ($used -ne $qt[0]) { throw "The MSVC environment uses Windows SDK $used, but Qt's binaries are built with $($qt[0]): set msvc-dev-cmd's sdk to $($qt[0])" }
$n = $used.Split('.')[2]
$keys = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*',
        'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*'
Get-ItemProperty $keys -ErrorAction SilentlyContinue |
    Where-Object { $_.DisplayName -like 'Windows Software Development Kit*' -and $_.DisplayName -match "\b10\.0\.$n\.\d+\b" } |
    ForEach-Object { Write-Host "Registered: $($_.DisplayName)" }
