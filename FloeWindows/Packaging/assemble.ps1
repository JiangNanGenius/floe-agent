# SPDX-License-Identifier: MPL-2.0
# Run from the repository with the pinned Windows toolchain installed.
[CmdletBinding()]
param([string]$Output = "$PSScriptRoot\..\out\app")
$ErrorActionPreference = 'Stop'
$root = (Resolve-Path "$PSScriptRoot\..").Path
$Output = [IO.Path]::GetFullPath($Output)
if (Test-Path $Output) { throw 'Publish to a fresh output directory' }
dotnet publish "$root\App\FloeAgent.csproj" -c Release --self-contained true -r win-x64 -o $Output -p:RestoreLockedMode=true -p:DebugType=None -p:DebugSymbols=false -m:4
if ($LASTEXITCODE) { throw 'Managed publish failed' }
$engine = New-Item -ItemType Directory -Path "$Output\Core"
Push-Location "$root\Core"
try {
    $swiftBin = (swift build --build-system native -c release --show-bin-path | Select-Object -Last 1).Trim()
    if ($LASTEXITCODE) { throw 'Cannot find Swift product' }
    Copy-Item "$swiftBin\FloeCoreHost.exe" $engine
    Get-ChildItem $swiftBin -Filter '*.dll' | Copy-Item -Destination $engine
    Get-ChildItem $swiftBin -Directory | Where-Object { $_.Name -match '\.(resources|bundle)$' } | Copy-Item -Destination $engine -Recurse
    $runtime = ((swift -print-target-info | ConvertFrom-Json).paths.runtimeLibraryPaths | Where-Object { $_ -match '\\Runtimes\\' } | Select-Object -First 1)
    if (!$runtime -or !(Test-Path "$runtime\swiftCore.dll")) { throw 'Swift runtime unavailable' }
    Copy-Item "$runtime\*.dll" $engine
    $redistributable = Get-ChildItem "${env:ProgramFiles}\Microsoft Visual Studio\*\*\VC\Redist\MSVC\*\x64\Microsoft.VC*.CRT" -Directory |
        Sort-Object FullName -Descending | Select-Object -First 1
    if (!$redistributable) { throw 'Missing x64 MSVC runtime' }
    foreach ($dest in $Output,$engine) { Copy-Item "$redistributable\*.dll" $dest }
} finally { Pop-Location }
Copy-Item "$root\Link\native\floe-link-native\target\release\floe_link_native.dll" $Output
Copy-Item "$root\..\LICENSE" "$Output\LICENSE.txt"
Copy-Item "$root\NOTICE.md" $Output
$licenses = New-Item -ItemType Directory "$Output\Licenses"
Copy-Item "$root\Core\Licenses\ZXing-Cpp.txt" $licenses
Copy-Item "$PSScriptRoot\Floe-Portable-Setup.cmd" $Output
$fonts = New-Item -ItemType Directory "$Output\Fonts"
$fontSource = 'https://raw.githubusercontent.com/notofonts/noto-cjk/f8d157532fbfaeda587e826d4cd5b21a49186f7c/Sans'
function Get-FloeFontInput([string]$resource, [string]$target, [string]$digest) {
    Invoke-WebRequest -Uri "$fontSource/$resource" -OutFile $target -MaximumRetryCount 3 -RetryIntervalSec 4
    if ((Get-FileHash -LiteralPath $target -Algorithm SHA256).Hash -ne $digest) { throw "Font input mismatch $resource" }
}
Get-FloeFontInput 'Mono/NotoSansMonoCJKsc-Regular.otf' "$fonts\NotoSansMonoCJKsc-Regular.otf" 'ec04cc376b34887cedbdf84074e2e226ed2761eeabdcb9173fc1dd7bfd153ef7'
Get-FloeFontInput 'LICENSE' "$licenses\NotoSansMonoCJKsc-OFL.txt" '6a73f9541c2de74158c0e7cf6b0a58ef774f5a780bf191f2d7ec9cc53efe2bf2'
foreach ($name in 'LICENSE.txt','NOTICE.txt') {
    Copy-Item "$root\..\FloeAgent\ThirdParty\swift-crypto\$name" "$licenses\swift-crypto-$name"
}
$runtimeRoot = Split-Path (Split-Path $runtime)
Get-ChildItem $runtimeRoot -File -Recurse -Include '*LICENSE*.txt','*NOTICE*.txt' | ForEach-Object {
    Copy-Item $_.FullName "$licenses\Swift-$($_.Name)" -Force
}
if ((Get-ChildItem -Path $Output -Recurse -File -Include '*.pdb','*.pfx','*.key','*.sqlite','*.pem').Count) {
    throw 'Unexpected private or debug payload'
}
foreach ($name in 'FloeAgent.exe','FloeAgent.dll','coreclr.dll','Core\FloeCoreHost.exe','Core\swiftCore.dll','floe_link_native.dll') {
    $file = Get-Item "$Output\$name"
    if (!$file.Length) { throw "Empty $name" }
}
Get-ChildItem -Recurse -File $Output | ForEach-Object {
    [PSCustomObject]@{ path = [IO.Path]::GetRelativePath($Output,$_.FullName); sha256 = (Get-FileHash -LiteralPath $_.FullName).Hash }
} | ConvertTo-Json | Set-Content -Encoding utf8NoBOM "$Output\..\windows-payload.json"
