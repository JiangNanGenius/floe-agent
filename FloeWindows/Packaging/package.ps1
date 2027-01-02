# SPDX-License-Identifier: MPL-2.0
# Release-bound Windows runner. Build first, test the installed package, then expose the exact bytes as CI artifacts.
$ErrorActionPreference = 'Stop'
$root = (Resolve-Path "$PSScriptRoot\..").Path
$version = '1.0.8'
$build = 17
$payload = "$root\out\app"
$release = New-Item -ItemType Directory "$root\out\release"
$evidence = New-Item -ItemType Directory -Force "$root\out\evidence"
$installer = "$release\Floe-Agent-Setup-$version-x64.exe"
$archive = "$release\Floe-Agent-$version-win-x64.zip"
function Assert-FloeVersion([string]$file) {
    $info = [Diagnostics.FileVersionInfo]::GetVersionInfo($file)
    if ("$($info.FileMajorPart).$($info.FileMinorPart).$($info.FileBuildPart).$($info.FilePrivatePart)" -ne "$version.$build") {
        throw "Wrong file version: $file"
    }
}
Assert-FloeVersion "$payload\FloeAgent.exe"
Assert-FloeVersion "$payload\FloeAgent.dll"
$manifest = [ordered]@{ identity='Floe.Agent'; channel='preview'; arch='x64'; version=$version; build=$build; entryPoint='FloeAgent.exe' }
$manifest | ConvertTo-Json | Set-Content "$payload\.floe-install.json" -Encoding utf8NoBOM
[IO.Compression.ZipFile]::CreateFromDirectory($payload, $archive, [IO.Compression.CompressionLevel]::Optimal, $false)
makensis.exe /V2 "/DPAYLOAD_INDEX=$root\out\windows-payload.json" "/DAPP_VERSION=$version" "/DAPP_BUILD=$build" "/DPUBLISH_DIR=$payload" "/DOUT_DIR=$release" "$root\Updates\setup\FloeAgent.nsi"
if ($LASTEXITCODE -or !(Test-Path $installer)) { throw 'NSIS failed' }
Assert-FloeVersion $installer
if ($env:GITHUB_ACTIONS -ne 'true' -or $env:RUNNER_ENVIRONMENT -ne 'github-hosted') {
    throw 'Clean installation acceptance requires the disposable Windows CI user'
}
$installation = "$env:LOCALAPPDATA\Floe Agent"
if (Test-Path $installation) { throw 'Expected a clean user profile' }
# Run the friend console against the release payload before any installation.
$qa = (New-Item -ItemType Directory -Path (Join-Path $env:RUNNER_TEMP ([guid]::NewGuid().ToString('N')))).FullName
$empty = (New-Item -ItemType Directory -Path "$qa\offline").FullName
$tests = "$qa\tests"
$lockHash = (Get-FileHash "$root\App\packages.lock.json").Hash
dotnet build "$root\Qualification\DeviceTasks\DeviceTasks.csproj" -c Release -r win-x64 --self-contained true --source "$empty" -p:NuGetAudit=false -p:UseSharedCompilation=false -p:BuildInParallel=false -p:DebugType=None -p:DebugSymbols=false -m:1 -o "$tests"
if ($LASTEXITCODE -or (Get-FileHash "$root\App\packages.lock.json").Hash -ne $lockHash) { throw 'Device test build or dependency lock mismatch' }
$assemblies = @('FloeAgent', 'Floe.Windows.Host', 'Floe.Windows.Link', 'Floe.Windows.Extensions', 'Floe.Windows.Updates')
foreach ($name in $assemblies) {
    if (!(Test-Path -LiteralPath "$tests\$name.dll" -PathType Leaf)) { throw "Missing test dependency $name" }
    Copy-Item -LiteralPath "$payload\$name.dll" -Destination "$tests\$name.dll" -Force
}
function Assert-ApprovalInputs {
    foreach ($name in $assemblies) {
        if ((Get-FileHash -LiteralPath "$tests\$name.dll").Hash -ne (Get-FileHash -LiteralPath "$payload\$name.dll").Hash) {
            throw "Different approval test input $name"
        }
    }
    if (Get-ChildItem -LiteralPath $payload -Recurse -Filter 'Floe.Windows.DeviceTests*') { throw 'Test host in payload' }
}
Assert-ApprovalInputs
$lines = @(& "$tests\Floe.Windows.DeviceTests.exe" --approval-preview --smoke-test after)
if ($LASTEXITCODE) { throw 'Approval or update qualification failed' }
$wanted = foreach ($language in @('zh','en')) {
    foreach ($case in @('full','patch','both-exact','body','patch-cut','title','both','literal')) {
        $notice = if ($case -in @('body','patch-cut','title','both')) { 'notice' } else { 'unchanged' }
        "PASS approval $language $case $notice"
    }
}
$actual = @($lines | Where-Object { $_ -clike 'PASS approval *' })
if ($actual.Count -ne 16 -or ($wanted -join [Environment]::NewLine) -cne ($actual -join [Environment]::NewLine)) { throw 'Approval case sequence mismatch' }
if ($lines -cnotcontains 'PASS 1.0.0 to 1.0.1 to 1.0.2 to 1.0.3 to 1.0.4 to 1.0.5 to 1.0.6 to 1.0.7 to 1.0.8 and monotonic patch/build checks') { throw 'Missing upgrade checks' }
Assert-ApprovalInputs
$actual
Write-Output 'PASS 16 approval previews against five release assemblies and update routing before install'
function Invoke-FloeChecks([string]$suite, [int]$expected) {
    Assert-ApprovalInputs
    $checks = @(& "$tests\Floe.Windows.DeviceTests.exe" $suite --smoke-test)
    if ($LASTEXITCODE -or @($checks | Where-Object { $_ -clike 'PASS *' }).Count -ne $expected) {
        throw "Incomplete release qualification $suite"
    }
    Assert-ApprovalInputs
    $checks
}
Invoke-FloeChecks '--provider-requests' 3
Invoke-FloeChecks '--workspace-return' 23
Invoke-FloeChecks '--transcript-reading' 12
Invoke-FloeChecks '--office-delivery' 15
Invoke-FloeChecks '--windows-access' 12
if (!(Test-Path "$payload\Floe-Portable-Setup.cmd")) { throw 'Missing optional setup' }
Copy-Item "$payload\Fonts" $tests -Recurse
Copy-Item "$payload\FloeAgent.exe" $tests
Invoke-FloeChecks '--portable-setup-check' 2
function Invoke-FloeSetup([string]$path) {
    $process = Start-Process -FilePath $path -ArgumentList '/S' -PassThru
    if (!$process.WaitForExit(180000) -or $process.ExitCode -ne 0) { throw "Installation step failed: $path" }
}
$runKey = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run'
function Get-FloeLogin {
    if (Test-Path -LiteralPath $runKey) { (Get-ItemProperty -LiteralPath $runKey -ErrorAction Stop).FloeAgent }
}
if (Get-FloeLogin) { throw 'Expected a clean sign-in entry' }
Invoke-FloeSetup $installer
if ((Get-FloeLogin) -ne ('"' + $installation + '\current\FloeAgent.exe" --tray')) { throw 'Sign-in entry missing' }
$app = "$installation\current\FloeAgent.exe"
if (!(Test-Path $app)) { throw 'Start entry missing after installation' }
foreach ($file in (Get-Content "$root\out\windows-payload.json" -Raw | ConvertFrom-Json)) {
    if ((Get-FileHash -LiteralPath "$installation\current\$($file.path)").Hash -ne $file.sha256) {
        throw "Installed bytes mismatch: $($file.path)"
    }
}
python "$root\Core\scripts\mock_endpoint_test.py" "$installation\current\Core\FloeCoreHost.exe"
if ($LASTEXITCODE) { throw 'Installed provider protocol tests failed' }
python "$PSScriptRoot\verify_app.py" "$app" "$evidence" --long-results
if ($LASTEXITCODE) { throw 'Installed application failed' }
python "$PSScriptRoot\verify_wire.py" "$evidence\control.json"
if ($LASTEXITCODE) { throw 'Remote task wire compatibility failed' }
$sentinel = "$env:LOCALAPPDATA\FloeAgent\Data\sentinel"
New-Item -ItemType Directory -Force (Split-Path $sentinel) | Out-Null
Set-Content $sentinel 'keep'
$qaRoot = Join-Path $env:RUNNER_TEMP ([guid]::NewGuid().ToString('N'))
$busy = New-Item -ItemType Directory -Path "$qaRoot\occupied"
Set-Content -LiteralPath "$busy\keep" -Value 'keep'
# NSIS requires /D to be the last argument, unquoted even with spaces.
$failed = Start-Process -FilePath $installer -ArgumentList "/S /D=$busy" -PassThru
if (!$failed.WaitForExit(180000) -or $failed.ExitCode -notin @(1,2) -or
    !(Test-Path $app) -or (Get-Content -LiteralPath "$busy\keep") -ne 'keep') { throw 'Failed move changed existing files' }
$custom = "$qaRoot\中文 路径 (测试)\Floe Agent"
$move = Start-Process -FilePath $installer -ArgumentList "/S /D=$custom" -PassThru
if (!$move.WaitForExit(180000) -or $move.ExitCode -ne 0) { throw 'Relocation failed' }
$entry = Get-ItemProperty 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall\Floe Agent'
if ((Get-FloeLogin) -ne ('"' + $custom + '\current\FloeAgent.exe" --tray')) { throw 'Sign-in path stale after move' }
if ($entry.InstallLocation -ne $custom -or (Test-Path $app) -or (Test-Path "$installation\versions") -or
    (Get-Item -LiteralPath "$custom\current").LinkType -ne 'Junction') { throw 'Relocation layout mismatch' }
foreach ($file in (Get-Content "$root\out\windows-payload.json" -Raw | ConvertFrom-Json)) {
    if ((Get-FileHash -LiteralPath "$custom\current\$($file.path)").Hash -ne $file.sha256) {
        throw "Relocation bytes mismatch: $($file.path)"
    }
}
$gate = '"echo hello"' | & "$custom\current\Core\FloeCoreHost.exe" --approval
if ($LASTEXITCODE -or $gate -ne 'clear') { throw 'Approval gate unavailable after relocation' }
python "$root\Core\scripts\mock_endpoint_test.py" "$custom\current\Core\FloeCoreHost.exe"
if ($LASTEXITCODE) { throw 'Relocated provider protocol tests failed' }
Invoke-FloeSetup "$custom\uninstall.exe"
$uninstallKey = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall\Floe Agent'
for ($i=0; $i -lt 45 -and (Test-Path $uninstallKey); $i++) { Start-Sleep 1 }
if (Get-FloeLogin) { throw 'Sign-in entry left behind' }
if ((Test-Path "$custom\current") -or (Test-Path $uninstallKey)) { throw 'Relocated application still installed' }
if ((Test-Path $app) -or !(Test-Path $sentinel) -or (Get-Content $sentinel) -ne 'keep') { throw 'Uninstall failed to preserve user files' }
# Exercise the published installer, independently of the staged release files.
$oldDir = New-Item -ItemType Directory -Path (Join-Path $env:RUNNER_TEMP ([guid]::NewGuid().ToString('N')))
$setupHash = (Get-FileHash -LiteralPath $installer -Algorithm SHA256).Hash
foreach ($baseline in @('1.0.7', '1.0.6', '1.0.5', '1.0.4', '1.0.3', '1.0.2', '1.0.1', '1.0.0', '1.0.0-preview.8')) {
    $oldName = "Floe-Agent-Setup-$baseline-x64.exe"
    $oldExe = Join-Path $oldDir.FullName $oldName
    Invoke-WebRequest -Uri "https://github.com/JiangNanGenius/floe-agent/releases/download/floe-windows-v$baseline/$oldName" -OutFile $oldExe -MaximumRetryCount 0 -TimeoutSec 180
    python "$PSScriptRoot\upgrade_preview.py" "$oldExe" "$installer" "$payload" "$version" "$build" "$evidence\upgrade-$baseline"
    if ($LASTEXITCODE) { throw "Manual upgrade verification failed for $baseline" }
    if ((Get-FileHash -LiteralPath $installer -Algorithm SHA256).Hash -ne $setupHash) { throw 'Installer changed' }
    if ((Test-Path $app) -or !(Test-Path $sentinel) -or (Get-Content $sentinel) -ne 'keep') { throw 'Upgrade uninstall failed' }
    Remove-Item -LiteralPath $oldExe
}
[IO.Directory]::Delete($oldDir.FullName)
$hashes = @{}
foreach($file in $installer,$archive) {
    $hashes[[IO.Path]::GetFileName($file)] = (Get-FileHash $file).Hash.ToLowerInvariant()
}
[ordered]@{ source=$env:GITHUB_SHA; run=$env:GITHUB_RUN_ID; build=$build; version=$version; hashes=$hashes } |
  ConvertTo-Json | Set-Content "$release\windows-build.json" -Encoding utf8NoBOM
