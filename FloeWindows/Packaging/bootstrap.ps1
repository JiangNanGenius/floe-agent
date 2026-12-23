# SPDX-License-Identifier: MPL-2.0
$ErrorActionPreference = 'Stop'
$installer = Join-Path $env:RUNNER_TEMP 'swift-installer.exe'
$url = 'https://download.swift.org/swift-6.4.4-release/windows10/swift-6.4.4-RELEASE/swift-6.4.4-RELEASE-windows10.exe'
curl.exe -fsSL --retry 3 $url -o $installer
if ($LASTEXITCODE -or (Get-FileHash $installer).Hash -ne 'EAD2FD8269437D2FBB993F076F05D04824A93B685F0D290D0CEDF4C35A51A525') { throw "Swift download integrity failure" }
$result = Start-Process -FilePath $installer -ArgumentList '-quiet','-norestart' -Wait -PassThru
if ($result.ExitCode -notin 0,3010) { throw "Swift installation failed: $($result.ExitCode)" }
Remove-Item $installer
foreach ($scope in 'Machine','User') {
    $paths = [Environment]::GetEnvironmentVariable('Path',$scope) -split ';'
    foreach ($path in $paths) {
        if ($path -match 'swift') {
            $path = [Environment]::ExpandEnvironmentVariables($path)
            $env:PATH = "$path;$env:PATH"
            Add-Content $env:GITHUB_PATH $path
        }
    }
    foreach ($key in 'SDKROOT','DEVELOPER_DIR','SWIFTFLAGS','SWIFT_DRIVER_SWIFT_FRONTEND_EXEC') {
        $value = [Environment]::GetEnvironmentVariable($key,$scope)
        if ($value) {
            Set-Item "env:$key" $value
            Add-Content $env:GITHUB_ENV "$key=$value"
        }
    }
}
swift --version
if ($LASTEXITCODE) { throw 'Swift missing' }
swift -print-target-info
rustc --version
dotnet --version
choco install nsis -y --no-progress
if ($LASTEXITCODE) { throw 'NSIS install failed' }
$nsis = "${env:ProgramFiles(x86)}\NSIS"
Add-Content $env:GITHUB_PATH $nsis
& "$nsis\makensis.exe" /VERSION
if ($LASTEXITCODE) { throw 'NSIS missing' }
