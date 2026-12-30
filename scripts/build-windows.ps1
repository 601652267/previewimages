$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

if ($env:OS -ne 'Windows_NT') {
    throw 'This script must run on Windows. Flutter cannot build Windows apps on macOS.'
}

$projectRoot = Split-Path -Parent $PSScriptRoot
$flutterCommand = Get-Command flutter -ErrorAction SilentlyContinue
if ($null -eq $flutterCommand) {
    throw 'Install Flutter 3.29.3 and add its bin folder to PATH. See WINDOWS_BUILD.md.'
}
$flutterPath = $flutterCommand.Source

function Invoke-Flutter {
    param([string[]] $FlutterArguments)
    & $flutterPath @FlutterArguments
    if ($LASTEXITCODE -ne 0) {
        throw "Flutter command failed: flutter $($FlutterArguments -join ' ')"
    }
}

function Get-VerifiedWebpFile {
    param([string] $Url, [string] $Destination, [string] $Sha256)
    Invoke-WebRequest -UseBasicParsing -Uri $Url -OutFile $Destination
    if ((Get-FileHash -LiteralPath $Destination -Algorithm SHA256).Hash -ne $Sha256) {
        throw "WebP download failed its SHA-256 check: $Destination"
    }
}

$vswhere = Join-Path ${env:ProgramFiles(x86)} 'Microsoft Visual Studio\Installer\vswhere.exe'
if (-not (Test-Path -LiteralPath $vswhere)) {
    throw 'Install Visual Studio 2022 with the Desktop development with C++ workload. See WINDOWS_BUILD.md.'
}
$visualStudioPath = & $vswhere -latest -products '*' -version '[17.0,18.0)' `
    -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath
if ([string]::IsNullOrWhiteSpace($visualStudioPath)) {
    throw 'Visual Studio 2022 C++ tools are missing. Install the Desktop development with C++ workload.'
}

$webpTemp = Join-Path ([System.IO.Path]::GetTempPath()) ("previewimages-webp-" + [guid]::NewGuid())
$previousCwebp = $env:PREVIEWIMAGES_TEST_CWEBP
$previousVerifier = $env:PREVIEWIMAGES_TEST_WEBP_VERIFIER
Push-Location $projectRoot
try {
    # On a fresh SDK, the first command also bootstraps the Flutter tool and
    # prints dependency resolution messages. Finish that before parsing JSON.
    Invoke-Flutter -FlutterArguments @('--version')
    $versionJson = & $flutterPath --version --machine
    if ($LASTEXITCODE -ne 0) {
        throw 'Unable to read the installed Flutter version.'
    }
    $flutterVersion = (($versionJson -join "`n") | ConvertFrom-Json).frameworkVersion
    if ($flutterVersion -ne '3.29.3') {
        throw "Use Flutter 3.29.3 for this project. Installed version: $flutterVersion"
    }

    Invoke-Flutter -FlutterArguments @('pub', 'get')
    Invoke-Flutter -FlutterArguments @('analyze', '--no-pub')

    New-Item -ItemType Directory -Path $webpTemp | Out-Null
    $webpZip = Join-Path $webpTemp 'webp.zip'
    Get-VerifiedWebpFile 'https://storage.googleapis.com/downloads.webmproject.org/releases/webp/libwebp-1.6.0-windows-x64.zip' $webpZip '48886f506b21f62e4661f0f4cbfca19800897c385128e8902542d29a950c93f1'
    Expand-Archive -LiteralPath $webpZip -DestinationPath $webpTemp
    $webpRoot = Join-Path $webpTemp 'libwebp-1.6.0-windows-x64'
    $webpEncoder = Join-Path $webpRoot 'bin\cwebp.exe'
    $webpVerifier = Join-Path $webpTemp 'webp-verifier.exe'
    $dartPath = Join-Path (Split-Path -Parent $flutterPath) 'dart.bat'
    & $dartPath compile exe --output $webpVerifier .\scripts\webp_verifier.dart
    if ($LASTEXITCODE -ne 0) {
        throw 'Unable to compile the WebP verification tool.'
    }
    $env:PREVIEWIMAGES_TEST_CWEBP = $webpEncoder
    $env:PREVIEWIMAGES_TEST_WEBP_VERIFIER = $webpVerifier
    Invoke-Flutter -FlutterArguments @('test', '--no-pub')
    Invoke-Flutter -FlutterArguments @('build', 'windows', '--release', '--no-pub')

    $releaseDirectory = Join-Path $projectRoot 'build\windows\x64\runner\Release'
    if (-not (Test-Path -LiteralPath (Join-Path $releaseDirectory 'previewimages.exe'))) {
        throw 'Expected x64 executable was not generated. Use a Windows x64 build environment.'
    }
    if (-not (Test-Path -LiteralPath (Join-Path $releaseDirectory 'flutter_windows.dll'))) {
        throw 'The Flutter runtime DLL is missing from the build output.'
    }
    if (-not (Test-Path -LiteralPath (Join-Path $releaseDirectory 'data\flutter_assets'))) {
        throw 'The Flutter assets are missing from the build output.'
    }
    $recycler = Join-Path $releaseDirectory 'previewimages_recycle.exe'
    if (-not (Test-Path -LiteralPath $recycler -PathType Leaf)) {
        throw 'The Recycle Bin helper is missing from the build output.'
    }
    $recycleProbe = Join-Path $webpTemp 'recycle smoke test'
    New-Item -ItemType Directory -Path $recycleProbe | Out-Null
    $probeInfo = New-Object System.Diagnostics.ProcessStartInfo -Property @{
        FileName = $recycler
        Arguments = '"{0}"' -f $recycleProbe
        UseShellExecute = $false
    }
    $probe = [System.Diagnostics.Process]::Start($probeInfo)
    try {
        if (-not $probe.WaitForExit(10000)) {
            $probe.Kill()
            throw 'The Recycle Bin helper did not return during its startup check.'
        }
        if ($probe.ExitCode -ne 1 -or -not (Test-Path -LiteralPath $recycleProbe -PathType Container)) {
            throw 'The Recycle Bin helper did not reject a directory argument.'
        }
    } finally {
        $probe.Dispose()
    }

    $distributionDirectory = Join-Path $projectRoot 'dist'
    $packageDirectory = Join-Path $distributionDirectory 'previewimages-windows-x64'
    if (Test-Path -LiteralPath $packageDirectory) {
        Remove-Item -LiteralPath $packageDirectory -Recurse -Force
    }
    New-Item -ItemType Directory -Path $packageDirectory -Force | Out-Null
    Copy-Item -Path (Join-Path $releaseDirectory '*') -Destination $packageDirectory -Recurse -Force

    $webpDirectory = Join-Path $packageDirectory 'webp'
    New-Item -ItemType Directory -Path $webpDirectory | Out-Null
    Copy-Item -LiteralPath $webpEncoder -Destination $webpDirectory
    Copy-Item -LiteralPath $webpVerifier -Destination $webpDirectory
    Get-VerifiedWebpFile 'https://raw.githubusercontent.com/webmproject/libwebp/v1.6.0/COPYING' (Join-Path $webpDirectory 'COPYING') '5aec868f669e384a22372a4e8a1a6cd7d44c64cd451f960ca69cc170d1e13acf'
    Get-VerifiedWebpFile 'https://raw.githubusercontent.com/webmproject/libwebp/v1.6.0/PATENTS' (Join-Path $webpDirectory 'PATENTS') 'cc3273e0694ea5896145e0677699b53471b03ea43021ddc50e7923fbb9f5023c'

    # Bundle the Visual C++ runtime for computers without Visual Studio installed.
    $redistRoot = Join-Path $visualStudioPath 'VC\Redist\MSVC'
    $crtDirectories = @(Get-ChildItem -LiteralPath $redistRoot -Directory |
        Sort-Object {
            # Recent Visual Studio installations also contain aliases like v143.
            if ($_.Name -match '^\d+(\.\d+){1,3}$') {
                [version]$_.Name
            } else {
                [version]'0.0'
            }
        } -Descending |
        ForEach-Object { Join-Path $_.FullName 'x64\Microsoft.VC143.CRT' } |
        Where-Object { Test-Path -LiteralPath $_ })
    if ($crtDirectories.Count -eq 0) {
        throw 'Visual C++ x64 runtime files are missing. Repair the Visual Studio C++ installation.'
    }
    Write-Host "Bundling Visual C++ runtime from $($crtDirectories[0])"
    Copy-Item -Path (Join-Path $crtDirectories[0] '*.dll') -Destination $packageDirectory -Force
    foreach ($runtime in @('msvcp140.dll', 'vcruntime140.dll', 'vcruntime140_1.dll')) {
        if (-not (Test-Path -LiteralPath (Join-Path $packageDirectory $runtime))) {
            throw "Missing runtime: $runtime"
        }
    }

    @'
Preview Images for Windows x64

Extract the entire ZIP, then double-click previewimages.exe.
Keep previewimages_recycle.exe, the DLL files, and the data and webp folders
beside the executable.

Convert recursively scans selected folders for static PNG and JPEG images.
The minimum source size defaults to 300 KB. Set it to 0 to disable it.
Optional immediate shutdown forces applications to close. Save your work first.
File failures are logged and shown the next time you open Convert.
Both modes replace verified, smaller files as they are converted and move
originals to the Recycle Bin. Lossy conversion changes pixels.

History automatically saves up to 30 preview arrangements, including
folder paths, region count, and browsing position. Use History to restore,
delete, or clear saved entries. Use Refresh to read changes from other windows.
Your image folders must remain accessible.
'@ | Set-Content -LiteralPath (Join-Path $packageDirectory 'README.txt') -Encoding UTF8

    $zipPath = Join-Path $distributionDirectory 'previewimages-windows-x64.zip'
    Compress-Archive -LiteralPath $packageDirectory -DestinationPath $zipPath -Force
    Write-Host "Build complete: $zipPath"
    Write-Host "Executable: $(Join-Path $packageDirectory 'previewimages.exe')"
} finally {
    $env:PREVIEWIMAGES_TEST_CWEBP = $previousCwebp
    $env:PREVIEWIMAGES_TEST_WEBP_VERIFIER = $previousVerifier
    if (Test-Path -LiteralPath $webpTemp) {
        Remove-Item -LiteralPath $webpTemp -Recurse -Force
    }
    Pop-Location
}
