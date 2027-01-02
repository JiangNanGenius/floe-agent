#requires -Version 7
<#
.SYNOPSIS
  Builds the Floe Agent Windows installer, deterministic payload and
  unsigned feed document for coordinator signing.

.DESCRIPTION
  1. Validates the pinned public key (FloeWindows/Updates/public.key).
  2. Packages the dotnet publish directory into a deterministic payload zip
     (sorted entries, fixed 1980-01-01 timestamps) -> reproducible SHA-256.
  3. Compiles the NSIS setup (user-level, selectable local folder).
  4. Emits an unsigned feed document naming both artifacts; the coordinator
     signs it with sign.py (raw 32-byte seed via stdin).

  Nothing here touches the private key.

.EXAMPLE
  pwsh tools/build_installer.ps1 -PublishDir out/publish -Version 1.0.6 -Build 15
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$PublishDir,
    [string]$Version = "1.0.6",
    [int]$Build = 15,
    [string]$OutDir = "out",
    [string]$UpdatesDir = (Join-Path $PSScriptRoot '..'),
    [string]$Python = "python"
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$UpdatesDir = (Resolve-Path $UpdatesDir).Path
$RepoRoot = (Resolve-Path (Join-Path $UpdatesDir "..\..")).Path
$PublishDir = (Resolve-Path $PublishDir).Path
$OutDir = New-Item -ItemType Directory -Force -Path $OutDir | ForEach-Object FullName

$publicKeyPath = Join-Path $UpdatesDir "public.key"
if (-not (Test-Path $publicKeyPath)) {
    throw "pinned public key '$publicKeyPath' is missing; provide it before building"
}
$publicKey = [Convert]::FromBase64String((Get-Content $publicKeyPath -Raw).Trim())
if ($publicKey.Length -ne 32) { throw "public.key must decode to 32 bytes" }
Write-Host "pinned public key OK ($($publicKey.Length) bytes)"

# --- deterministic payload zip ------------------------------------------------
$payloadName = "Floe-Agent-$Version-win-x64.zip"
$payloadPath = Join-Path $OutDir $payloadName
if (Test-Path $payloadPath) { Remove-Item $payloadPath -Force }

Add-Type -AssemblyName System.IO.Compression
$epoch = [DateTimeOffset]::new(1980, 1, 1, 0, 0, 0, [TimeSpan]::Zero)
$zip = [System.IO.Compression.ZipFile]::Open($payloadPath, "Create")
try {
    $files = Get-ChildItem -Path $PublishDir -Recurse -File |
        Sort-Object { $_.FullName.Substring($PublishDir.Length).Replace("\", "/") }
    foreach ($file in $files) {
        $entryName = $file.FullName.Substring($PublishDir.Length).TrimStart("\", "/").Replace("\", "/")
        [System.IO.Compression.ZipFileExtensions]::CreateEntryFromFile(
            $zip, $file.FullName, $entryName, "Optimal") | Out-Null
    }
    foreach ($entry in $zip.Entries) { $entry.LastWriteTime = $epoch }
}
finally {
    $zip.Dispose()
}

# --- NSIS setup ----------------------------------------------------------------
$setupName = "Floe-Agent-Setup-$Version-x64.exe"
$setupPath = Join-Path $OutDir $setupName
$nsi = Join-Path $UpdatesDir "setup\FloeAgent.nsi"
$makensis = Get-Command makensis -ErrorAction SilentlyContinue
if (-not $makensis) { throw "makensis not found on PATH" }
$index = Join-Path $OutDir "windows-payload.json"
Get-ChildItem -LiteralPath $PublishDir -Recurse -File | Where-Object { $_.FullName -ne (Join-Path $PublishDir ".floe-install.json") } | ForEach-Object {
    [PSCustomObject]@{ path = [IO.Path]::GetRelativePath($PublishDir,$_.FullName); sha256 = (Get-FileHash -LiteralPath $_.FullName).Hash }
} | ConvertTo-Json | Set-Content -Encoding utf8NoBOM -LiteralPath $index
& $makensis.Source "/DPAYLOAD_INDEX=$index" "/DAPP_VERSION=$Version" "/DAPP_BUILD=$Build" `
    "/DPUBLISH_DIR=$PublishDir" "/DOUT_DIR=$OutDir" $nsi
if ($LASTEXITCODE -ne 0) { throw "makensis failed with exit $LASTEXITCODE" }

# --- unsigned feed --------------------------------------------------------------
function Get-Sha256([string]$Path) {
    (Get-FileHash -Algorithm SHA256 -Path $Path).Hash.ToLowerInvariant()
}
function Get-Size([string]$Path) {
    (Get-Item $Path).Length
}

$tag = "floe-windows-v$Version"
$assetBase = "https://github.com/JiangNanGenius/floe-agent/releases/download/$tag"

$feed = [ordered]@{
    schema    = 1
    identity  = "Floe.Agent"
    channel   = "preview"
    arch      = "x64"
    releasedAt = (Get-Date).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ssZ")
    releases  = @(
        [ordered]@{
            version   = $Version
            build     = $Build
            notes     = "Floe Agent $Version (build $Build) Windows."
            artifacts = [ordered]@{
                installer = [ordered]@{
                    name   = $setupName
                    url    = "$assetBase/$setupName"
                    size   = Get-Size $setupPath
                    sha256 = Get-Sha256 $setupPath
                }
                payload = [ordered]@{
                    name   = $payloadName
                    url    = "$assetBase/$payloadName"
                    size   = Get-Size $payloadPath
                    sha256 = Get-Sha256 $payloadPath
                }
            }
        }
    )
}

$unsignedPath = Join-Path $OutDir "preview.unsigned.json"
($feed | ConvertTo-Json -Depth 8) | Set-Content -Encoding utf8NoBom -Path $unsignedPath

Write-Host ""
Write-Host "artifacts:" -ForegroundColor Green
Write-Host "  installer: $setupPath"
Write-Host "  payload:   $payloadPath"
Write-Host "  unsigned:  $unsignedPath"
Write-Host ""
Write-Host "Unsigned local candidate only. Release packages must pass the Windows workflow and prepare_feed.py."
