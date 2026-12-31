[CmdletBinding()]
param(
    [string]$CoreRoot = (Join-Path $PSScriptRoot '..\..\..\core'),
    [string]$KernelRoot = $env:OCP_ERIKA_ROOT,
    [ValidateSet('Debug', 'Release')][string]$Configuration = 'Debug',
    [ValidateSet('x64', 'ARM64')][string]$Platform = 'x64',
    [string]$LibClangPath = $env:LIBCLANG_PATH,
    [string]$KernelCargoHome = $env:CARGO_HOME,
    [switch]$Offline,
    [switch]$SkipNative,
    [switch]$SkipManaged
)
$ErrorActionPreference = 'Stop'
$workspace = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..'))
$coreSource = (Resolve-Path -LiteralPath $CoreRoot).Path
$nativeOutput = Join-Path $workspace "native\OcPlayerCore\$Platform"
function Invoke-Checked([string]$Executable, [string[]]$Arguments) {
    & $Executable @Arguments
    if ($LASTEXITCODE -ne 0) { throw "$Executable failed ($LASTEXITCODE)." }
}
function Read-ManifestField([string]$ManifestPath, [string]$Key) {
    if (!(Test-Path -LiteralPath $ManifestPath)) { return $null }
    foreach ($line in [IO.File]::ReadAllLines($ManifestPath)) {
        if ($line -match ("^\s*" + [regex]::Escape($Key) + ":\s*(\S+)\s*$")) { return $Matches[1] }
    }
    return $null
}
function Resolve-DotNet10Exe {
    $appsParent = Split-Path -Parent $workspace
    $repoRoot = if ($appsParent) { Split-Path -Parent $appsParent } else { $null }
    $dotnetCommand = Get-Command dotnet -ErrorAction SilentlyContinue
    $candidates = @(
        [Environment]::GetEnvironmentVariable("DOTNET_ROOT_$($Platform.ToUpperInvariant())"),
        $env:DOTNET_ROOT,
        $(if ($repoRoot) { Join-Path $repoRoot 'artifacts\tools\dotnet-sdk' }),
        (Join-Path $workspace 'artifacts\tools\dotnet-sdk'),
        $(if ($dotnetCommand) { Split-Path -Parent $dotnetCommand.Source }),
        (Join-Path $env:LOCALAPPDATA 'Microsoft\dotnet'),
        (Join-Path $env:ProgramFiles 'dotnet')
    )
    foreach ($candidate in $candidates) {
        if (-not $candidate) { continue }
        $exe = Join-Path $candidate 'dotnet.exe'
        $sdkDir = Join-Path $candidate 'sdk'
        if ((Test-Path -LiteralPath $exe) -and (Test-Path -LiteralPath $sdkDir) -and (Get-ChildItem -LiteralPath $sdkDir -Directory -Filter '10.*' -ErrorAction SilentlyContinue | Select-Object -First 1)) {
            return $exe
        }
    }
    return 'dotnet'
}
$dotnetExe = Resolve-DotNet10Exe
if (!$SkipNative) {
    $pin = Get-Content -LiteralPath (Join-Path $workspace 'Config\Kernel.version.json') -Raw | ConvertFrom-Json
    if (!$KernelRoot) { throw "Pass -KernelRoot for liberika $($pin.tag) prepared with Scripts/prepare-kernel.ps1 (see docs/core-integration.md)." }
    $kernelSource = (Resolve-Path -LiteralPath $KernelRoot).Path
    $package = if ($Platform -eq 'ARM64') { 'erika-capi-windows-arm64' } else { 'erika-capi-windows-x64' }
    $expectedSha256 = if ($Platform -eq 'ARM64') { [string]$pin.windowsArm64ReleaseSha256 } else { [string]$pin.windowsX64ReleaseSha256 }
    if ([string]::IsNullOrWhiteSpace($expectedSha256)) {
        throw "Missing pinned SHA-256 for $package in Config/Kernel.version.json."
    }
    $expectedSha256 = $expectedSha256.Trim().ToLowerInvariant()
    $bundleDir = if (Test-Path -LiteralPath (Join-Path $kernelSource "$package\MANIFEST.txt")) {
        Join-Path $kernelSource $package
    } elseif (Test-Path -LiteralPath (Join-Path $kernelSource 'MANIFEST.txt')) {
        $kernelSource
    } else {
        throw "Prepared liberika $($pin.tag) bundle missing under $kernelSource. Run Scripts/prepare-kernel.ps1."
    }
    $manifestPath = Join-Path $bundleDir 'MANIFEST.txt'
    $bundleName = Read-ManifestField $manifestPath 'bundle'
    $kernelRef = Read-ManifestField $manifestPath 'ref'
    $kernelCommit = Read-ManifestField $manifestPath 'commit'
    if ($bundleName -ne $package -or $kernelRef -ne $pin.tag -or $kernelCommit -ne $pin.commit) {
        throw "Expected liberika $package $($pin.tag) at $($pin.commit), got $bundleName $kernelRef at $kernelCommit. Run Scripts/prepare-kernel.ps1."
    }
    $cachedZip = Join-Path $kernelSource "downloads\$package-$($pin.tag).zip"
    if (Test-Path -LiteralPath $cachedZip) {
        $actualZipSha = (Get-FileHash -LiteralPath $cachedZip -Algorithm SHA256).Hash.ToLowerInvariant()
        if ($actualZipSha -ne $expectedSha256) {
            throw "Cached $package.zip SHA-256 mismatch: expected $expectedSha256, got $actualZipSha."
        }
    }
    $prebuiltDll = Join-Path $bundleDir 'lib\erika_capi.dll'
    if (!(Test-Path -LiteralPath $prebuiltDll)) { throw "Missing prebuilt erika_capi.dll in $bundleDir." }

    $vswhere = Join-Path ${env:ProgramFiles(x86)} 'Microsoft Visual Studio\Installer\vswhere.exe'
    $installation = & $vswhere -latest -products '*' -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath
    if (!$installation) { throw 'Visual Studio C++ Build Tools are required.' }
    $vcvars = Join-Path $installation ('VC\Auxiliary\Build\' + $(if ($Platform -eq 'x64') { 'vcvars64.bat' } else { 'vcvarsamd64_arm64.bat' }))
    $buildEnvironment = & $env:COMSPEC /d /s /c ('"{0}" >nul && set' -f $vcvars)
    if ($LASTEXITCODE -ne 0) { throw 'MSVC environment initialization failed.' }
    foreach ($entry in $buildEnvironment) {
        if ($entry -match '^([^=]+)=(.*)$') { [Environment]::SetEnvironmentVariable($matches[1], $matches[2], 'Process') }
    }
    $target = if ($Platform -eq 'x64') { 'x86_64-pc-windows-msvc' } else { 'aarch64-pc-windows-msvc' }
    $profile = $Configuration.ToLowerInvariant()
    # MSVC's C7 debug-record writer rejects ring's long generated command line
    # under this checkout. Keep dev builds unoptimized without native symbols;
    # managed Debug symbols are still emitted by dotnet.
    if ($Configuration -eq 'Debug') { $env:CARGO_PROFILE_DEV_DEBUG = '0' }
    $cargoOptions = @('--locked', '--target', $target, '--jobs', '2')
    if ($Offline) { $cargoOptions += '--offline' }
    if ($Configuration -eq 'Release') { $cargoOptions += '--release' }
    $coreTarget = Join-Path $workspace 'artifacts\core-target'
    Invoke-Checked cargo (@('build', '--manifest-path', "$coreSource\Cargo.toml", '--target-dir', $coreTarget, '-p', 'ocp-ffi') + $cargoOptions)

    New-Item -ItemType Directory -Force -Path $nativeOutput | Out-Null
    Copy-Item -LiteralPath "$coreTarget\$target\$profile\ocp_ffi.dll" -Destination $nativeOutput -Force
    Copy-Item -LiteralPath $prebuiltDll -Destination "$nativeOutput\erika_capi.dll" -Force
    [ordered]@{
        coreCommit = (& git -C $coreSource rev-parse HEAD).Trim()
        kernelRoot = $bundleDir
        kernelRepository = $pin.repository
        kernelTag = $pin.tag
        kernelCommit = $kernelCommit
        kernelArchive = "$package.zip"
        kernelArchiveSha256 = $expectedSha256
        kernelFeatures = @('libass','wgpu','embedded-fallback-font','artcnn-r8f64')
        kernelVersion = [string]$pin.version
        target = $target
        configuration = $Configuration
        coreSha256 = (Get-FileHash -LiteralPath "$nativeOutput\ocp_ffi.dll").Hash
        erikaSha256 = (Get-FileHash -LiteralPath "$nativeOutput\erika_capi.dll").Hash
        kernelPatches = @()
    } | ConvertTo-Json | Set-Content -LiteralPath "$nativeOutput\build-receipt.json" -Encoding utf8
    $metadataPath = Join-Path $workspace 'artifacts\core-license-metadata.json'
    $metadata = & cargo metadata --locked --manifest-path "$coreSource\Cargo.toml" --format-version 1 --filter-platform $target
    if ($LASTEXITCODE -ne 0) { throw 'Core dependency metadata failed.' }
    [IO.File]::WriteAllText($metadataPath, ($metadata -join "`n"))
    $nugetRoot = if ($env:NUGET_PACKAGES) { $env:NUGET_PACKAGES } else { Join-Path $env:USERPROFILE '.nuget\packages' }
    Invoke-Checked $dotnetExe @('restore', "$workspace\src\OcPlayer.Windows\OcPlayer.Windows.csproj", "-p:Platform=$Platform", "-p:OcpCoreRoot=$coreSource\")
    & (Join-Path $PSScriptRoot 'generate-license-catalog.ps1') -Metadata $metadataPath -Kernel $bundleDir -Nuget $nugetRoot -Output "$workspace\src\OcPlayer.Windows\Services\OpenSourceCatalog.Generated.cs"
}
if (!$SkipManaged) {
    Invoke-Checked $dotnetExe @('build', "$workspace\OcPlayer.sln", '-c', $Configuration, "-p:Platform=$Platform", "-p:OcpCoreRoot=$coreSource\", "-p:OcpNativeDirectory=$nativeOutput\")
}
