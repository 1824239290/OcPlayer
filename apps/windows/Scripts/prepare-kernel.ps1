[CmdletBinding()]
param(
    [string]$KernelRoot,
    [ValidateSet('x64','ARM64')][string]$Platform = 'x64',
    [string]$NativeArchiveCache,
    [string]$KernelCargoHome = $env:CARGO_HOME,
    [int]$Jobs = 8,
    [switch]$PrepareOnly,
    [switch]$Offline
)
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.IO.Compression.FileSystem
$workspace = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..'))
$pin = Get-Content -LiteralPath "$workspace\Config\Kernel.version.json" -Raw | ConvertFrom-Json
if (!$KernelRoot) { $KernelRoot = Join-Path $workspace "artifacts\liberika-$($pin.tag)" }
$source = [IO.Path]::GetFullPath($KernelRoot)
$package = if ($Platform -eq 'ARM64') { 'erika-capi-windows-arm64' } else { 'erika-capi-windows-x64' }
$expectedSha256 = if ($Platform -eq 'ARM64') { [string]$pin.windowsArm64ReleaseSha256 } else { [string]$pin.windowsX64ReleaseSha256 }
if ([string]::IsNullOrWhiteSpace($expectedSha256)) {
    throw "Missing pinned SHA-256 for $package in Config/Kernel.version.json."
}
$expectedSha256 = $expectedSha256.Trim().ToLowerInvariant()
$repoMatch = [regex]::Match([string]$pin.repository, 'github\.com[:/]([^/]+/[^/]+?)(?:\.git)?/?$')
if (!$repoMatch.Success) { throw "Unsupported liberika repository URL: $($pin.repository)" }
$repoSlug = $repoMatch.Groups[1].Value

function Read-ManifestField([string]$ManifestPath, [string]$Key) {
    if (!(Test-Path -LiteralPath $ManifestPath)) { return $null }
    foreach ($line in [IO.File]::ReadAllLines($ManifestPath)) {
        if ($line -match ("^\s*" + [regex]::Escape($Key) + ":\s*(\S+)\s*$")) { return $Matches[1] }
    }
    return $null
}

function Test-BundleReady([string]$BundleDir) {
    $manifest = Join-Path $BundleDir 'MANIFEST.txt'
    $dll = Join-Path $BundleDir 'lib\erika_capi.dll'
    $license = Join-Path $BundleDir 'LICENSE'
    $licensesDir = Join-Path $BundleDir 'licenses'
    if (!(Test-Path -LiteralPath $manifest) -or !(Test-Path -LiteralPath $dll) -or
        !(Test-Path -LiteralPath $license) -or !(Test-Path -LiteralPath $licensesDir)) { return $false }
    return (Read-ManifestField $manifest 'bundle') -eq $package -and
           (Read-ManifestField $manifest 'ref') -eq $pin.tag -and
           (Read-ManifestField $manifest 'commit') -eq $pin.commit
}

$downloads = Join-Path $source 'downloads'
$zipPath = Join-Path $downloads "$package-$($pin.tag).zip"
$bundleDir = Join-Path $source $package
[IO.Directory]::CreateDirectory($downloads) | Out-Null

if ($NativeArchiveCache -and !(Test-Path -LiteralPath $zipPath)) {
    foreach ($candidateName in @("$package-$($pin.tag).zip", "$package.zip")) {
        $candidate = Join-Path $NativeArchiveCache $candidateName
        if (Test-Path -LiteralPath $candidate) {
            Copy-Item -LiteralPath $candidate -Destination $zipPath -Force
            break
        }
    }
}

if (Test-Path -LiteralPath $zipPath) {
    $actual = (Get-FileHash -LiteralPath $zipPath -Algorithm SHA256).Hash.ToLowerInvariant()
    if ($actual -ne $expectedSha256) {
        if ($Offline) { throw "Cached $zipPath SHA-256 mismatch: expected $expectedSha256, got $actual." }
        Remove-Item -LiteralPath $zipPath -Force
    }
}

if (!(Test-Path -LiteralPath $zipPath)) {
    if ($Offline) { throw "Offline mode requires cached $package archive at $zipPath." }
    $url = "https://github.com/$repoSlug/releases/download/$($pin.tag)/$package.zip"
    $tempZip = "$zipPath.download"
    if (Test-Path -LiteralPath $tempZip) { Remove-Item -LiteralPath $tempZip -Force }
    $curl = Get-Command 'curl.exe' -ErrorAction SilentlyContinue
    if ($curl) {
        & $curl.Source --fail --location --retry 3 --retry-delay 5 --silent --show-error --output $tempZip $url
        if ($LASTEXITCODE -ne 0) {
            if (Test-Path -LiteralPath $tempZip) { Remove-Item -LiteralPath $tempZip -Force }
            throw "Failed to download $url (curl exit $LASTEXITCODE)."
        }
    } else {
        Invoke-WebRequest -Uri $url -OutFile $tempZip -UseBasicParsing
    }
    $actual = (Get-FileHash -LiteralPath $tempZip -Algorithm SHA256).Hash.ToLowerInvariant()
    if ($actual -ne $expectedSha256) {
        Remove-Item -LiteralPath $tempZip -Force
        throw "$package.zip SHA-256 mismatch: expected $expectedSha256, got $actual."
    }
    Move-Item -LiteralPath $tempZip -Destination $zipPath -Force
}

$verifiedZipHash = (Get-FileHash -LiteralPath $zipPath -Algorithm SHA256).Hash.ToLowerInvariant()
if ($verifiedZipHash -ne $expectedSha256) {
    throw "$package.zip SHA-256 mismatch: expected $expectedSha256, got $verifiedZipHash."
}

if ($PrepareOnly -and (Test-BundleReady $bundleDir)) {
    Write-Output $source
    return
}

if (!(Test-BundleReady $bundleDir)) {
    $staging = Join-Path $source (".extract-$package-" + [Guid]::NewGuid().ToString('N'))
    [IO.Directory]::CreateDirectory($staging) | Out-Null
    $stagingFull = [IO.Path]::GetFullPath($staging).TrimEnd('\') + '\'
    try {
        $archive = [IO.Compression.ZipFile]::OpenRead($zipPath)
        try {
            foreach ($entry in $archive.Entries) {
                $entryPath = $entry.FullName.Replace('/', '\')
                if ([IO.Path]::IsPathRooted($entryPath) -or $entryPath -match '(^|\\)\.\.(\\|$)') {
                    throw "Refusing unsafe archive entry: $($entry.FullName)"
                }
                $destination = [IO.Path]::GetFullPath((Join-Path $staging $entryPath))
                if (!$destination.StartsWith($stagingFull, [StringComparison]::OrdinalIgnoreCase)) {
                    throw "Refusing zip-slip archive entry: $($entry.FullName)"
                }
                if ($entry.FullName.EndsWith('/') -or $entry.FullName.EndsWith('\') -or [string]::IsNullOrEmpty($entry.Name)) {
                    [IO.Directory]::CreateDirectory($destination) | Out-Null
                } else {
                    [IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($destination)) | Out-Null
                    [IO.Compression.ZipFileExtensions]::ExtractToFile($entry, $destination, $true)
                }
            }
        } finally { $archive.Dispose() }
        $stagedBundle = Join-Path $staging $package
        if (!(Test-BundleReady $stagedBundle)) {
            throw "Extracted $package.zip failed MANIFEST/layout verification for $($pin.tag) ($($pin.commit))."
        }
        if (Test-Path -LiteralPath $bundleDir) { Remove-Item -LiteralPath $bundleDir -Recurse -Force }
        Move-Item -LiteralPath $stagedBundle -Destination $bundleDir
    } finally {
        if (Test-Path -LiteralPath $staging) { Remove-Item -LiteralPath $staging -Recurse -Force }
    }
}

Write-Output $source
