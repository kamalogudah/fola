# Install Fola from an unpacked release archive (Windows).
#
#   .\install.ps1                      # install to %LOCALAPPDATA%\Fola
#   .\install.ps1 -Prefix C:\Fola
#   .\install.ps1 -Uninstall [-Prefix DIR]
#
# Layout: PREFIX\bin, PREFIX\lib\fola\runtime\TRIPLE, PREFIX\include.
param(
    [string]$Prefix = (Join-Path $env:LOCALAPPDATA 'Fola'),
    [switch]$Uninstall
)
$ErrorActionPreference = 'Stop'
$bin = Join-Path $Prefix 'bin'

if ($Uninstall) {
    if (Test-Path $Prefix) { Remove-Item -Recurse -Force $Prefix }
    $path = [Environment]::GetEnvironmentVariable('Path', 'User')
    $new = ($path -split ';' | Where-Object { $_ -and $_ -ne $bin }) -join ';'
    [Environment]::SetEnvironmentVariable('Path', $new, 'User')
    Write-Host "Removed Fola from $Prefix"
    exit 0
}

$from = $PSScriptRoot
if (-not (Test-Path (Join-Path $from 'bin'))) { throw "'$from' has no bin directory; run this from an unpacked release." }

New-Item -ItemType Directory -Force $Prefix | Out-Null
foreach ($d in 'bin', 'lib', 'include') {
    $src = Join-Path $from $d
    if (Test-Path $src) { Copy-Item -Recurse -Force $src $Prefix }
}

$path = [Environment]::GetEnvironmentVariable('Path', 'User')
if (($path -split ';') -notcontains $bin) {
    [Environment]::SetEnvironmentVariable('Path', "$path;$bin", 'User')
    Write-Host "Added $bin to your user PATH (open a new terminal)."
}
Write-Host "Installed Fola into $Prefix"
