# Build and install the DSH selection-translate helper for Windows.
#
# Usage (from PowerShell):
#   powershell -ExecutionPolicy Bypass -File windows\build-app.ps1
#   powershell -ExecutionPolicy Bypass -File windows\build-app.ps1 -NoKill
#   powershell -ExecutionPolicy Bypass -File windows\build-app.ps1 -BuildOnly
#
# The helper is a small .NET Framework WinForms app, built with the C#
# compiler that ships with Windows. It uses Windows' own System.Speech voices
# for local read-aloud and calls the DSH host bridge for DeepSeek speech.

[CmdletBinding()]
param(
    [switch]$NoKill,
    [switch]$BuildOnly
)

$ErrorActionPreference = 'Stop'

$root = Split-Path -Parent $MyInvocation.MyCommand.Path
$source = Join-Path $root 'app\Program.cs'
$build = Join-Path $root '.build'

if (-not (Test-Path $source)) {
    throw "Source file not found: $source"
}

$candidates = @(
    (Join-Path $env:WINDIR 'Microsoft.NET\Framework64\v4.0.30319\csc.exe'),
    (Join-Path $env:WINDIR 'Microsoft.NET\Framework\v4.0.30319\csc.exe')
)
$csc = $candidates | Where-Object { Test-Path $_ } | Select-Object -First 1
if (-not $csc) {
    throw 'Could not find the .NET Framework C# compiler (csc.exe). Install .NET Framework 4.x.'
}

$fwDir = Split-Path -Parent $csc
$references = @(
    (Join-Path $fwDir 'System.dll'),
    (Join-Path $fwDir 'System.Core.dll'),
    (Join-Path $fwDir 'System.Drawing.dll'),
    (Join-Path $fwDir 'System.Windows.Forms.dll')
)

$speech = Join-Path $fwDir 'System.Speech.dll'
if (-not (Test-Path $speech)) {
    $gac = Join-Path $env:WINDIR 'Microsoft.NET\assembly\GAC_MSIL\System.Speech'
    $found = Get-ChildItem -Path $gac -Filter 'System.Speech.dll' -Recurse -ErrorAction SilentlyContinue |
        Select-Object -First 1
    if ($found) { $speech = $found.FullName }
}
if (-not (Test-Path $speech)) {
    throw 'Could not find System.Speech.dll, needed for the local Windows speech service.'
}
$references += $speech

foreach ($reference in $references) {
    if (-not (Test-Path $reference)) {
        throw "Missing reference assembly: $reference"
    }
}

New-Item -ItemType Directory -Force -Path $build | Out-Null
$output = Join-Path $build 'DSHSelectionTranslate.exe'

$compilerArgs = @(
    '/nologo',
    '/target:winexe',
    '/optimize+',
    '/codepage:65001',
    "/out:$output"
)
foreach ($reference in $references) {
    $compilerArgs += "/r:$reference"
}
$compilerArgs += $source

Write-Host 'Compiling DSHSelectionTranslate.exe ...'
& $csc @compilerArgs
if ($LASTEXITCODE -ne 0) {
    throw "Compilation failed (csc exit code $LASTEXITCODE)."
}

if ($BuildOnly) {
    Write-Host "Built: $output"
    return
}

$destinationDirectory = Join-Path $env:LOCALAPPDATA 'DSH\SelectionTranslate'
New-Item -ItemType Directory -Force -Path $destinationDirectory | Out-Null

if (-not $NoKill) {
    Get-Process -Name 'DSHSelectionTranslate' -ErrorAction SilentlyContinue |
        Stop-Process -Force -ErrorAction SilentlyContinue
    Start-Sleep -Milliseconds 300
}

$destination = Join-Path $destinationDirectory 'DSHSelectionTranslate.exe'
Copy-Item -Force $output $destination

Write-Host "Installed: $destination"
Write-Host 'Now reload the plugin in DSH (disable it, then enable it) or restart DSH.'
