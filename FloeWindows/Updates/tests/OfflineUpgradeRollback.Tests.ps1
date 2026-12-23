#requires -Version 7
<#
.SYNOPSIS
  Offline upgrade / rollback / tamper tests for Floe.Windows.Updates.

.DESCRIPTION
  Exercises the real library against a loopback fixture server:
    * two-build upgrade with health-confirmed switch
    * durable rollback when the new build never becomes healthy
    * payload tamper refusal (signed hash mismatch)
    * bad-signature and wrong-channel feed refusal
    * monotonic build guard (equal/older builds offer nothing)
    * redirect handling for the payload download
    * sign.py key-mismatch refusal (coordinator contract)
    * user-data preservation across update, rollback and uninstall simulation

  Junction-dependent scenarios run on Windows only; feed-verification
  scenarios also run on macOS/Linux pwsh. No network beyond 127.0.0.1.
  Exit code 0 = all passed, 1 = at least one failure.

.EXAMPLE
  pwsh tests/OfflineUpgradeRollback.Tests.ps1
#>
[CmdletBinding()]
param(
    # tests/ -> Updates -> FloeWindows -> repo root (3 levels up).
    [string]$RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot "..\..\..")).Path,
    [string]$WorkDir,
    [string]$DotNet = "dotnet",
    [string]$Python = "python"
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

# --------------------------------------------------------------------------- setup
$UpdatesSrc = Join-Path $RepoRoot "FloeWindows/Updates"
if (-not $WorkDir) {
    $WorkDir = Join-Path ([IO.Path]::GetTempPath()) ("floe-updates-tests-" + [Guid]::NewGuid().ToString("N"))
}
New-Item -ItemType Directory -Force -Path $WorkDir | Out-Null
$WorkDir = (Resolve-Path $WorkDir).Path

$Workspace = Join-Path $WorkDir "Updates"
$HostBin = Join-Path $WorkDir "hostbin"
$ServerRoot = Join-Path $WorkDir "server"
$Profile = Join-Path $WorkDir "profile"
$InstallRoot = Join-Path $Profile "Floe Agent"
$UserData = Join-Path $Profile "FloeAgent/Data"
$SeedPath = Join-Path $WorkDir "seed.bin"
$BadSeedPath = Join-Path $WorkDir "seed-b.bin"
$StatePath = Join-Path $InstallRoot "updates/state.json"
$ApplyLog = Join-Path $InstallRoot "updates/apply.log"
$HostExe = Join-Path $HostBin "FloeAgent.exe"
if (-not $IsWindows) { $HostExe = Join-Path $HostBin "FloeAgent" }

$script:Results = [System.Collections.Generic.List[object]]::new()
$script:Port = 0

function Write-Info([string]$Message) { Write-Host "[tests] $Message" -ForegroundColor Cyan }
function Write-Diag([string]$Message) { Write-Host "[diag ] $Message" -ForegroundColor DarkGray }

function Add-Result([string]$Name, [string]$Status, [string]$Detail) {
    $script:Results.Add([pscustomobject]@{ Name = $Name; Status = $Status; Detail = $Detail })
    $color = @{ PASS = "Green"; FAIL = "Red"; SKIP = "Yellow" }[$Status]
    $suffix = if ($Detail) { " - $Detail" } else { "" }
    Write-Host ("[{0}] {1}{2}" -f $Status, $Name, $suffix) -ForegroundColor $color
}

function Assert-True([bool]$Condition, [string]$Message) {
    if (-not $Condition) { throw "assertion failed: $Message" }
}

function Invoke-HostCommand([string[]]$Arguments) {
    $output = & $HostExe @Arguments 2>&1 | ForEach-Object { "$_" }
    return @{ Output = $output; ExitCode = $global:LASTEXITCODE }
}

function Wait-Condition([scriptblock]$Condition, [int]$TimeoutSec = 30, [int]$IntervalMs = 250) {
    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    while ((Get-Date) -lt $deadline) {
        if (& $Condition) { return $true }
        Start-Sleep -Milliseconds $IntervalMs
    }
    return $false
}

function Get-CurrentName {
    $link = Join-Path $InstallRoot "current"
    if (-not (Test-Path $link)) { return $null }
    $target = (Get-Item $link).Target
    if (-not $target) { return $null }
    # .Target is a single string on some pwsh builds; [0] would return a char.
    if ($target -is [array]) { return (Split-Path $target[0] -Leaf) }
    return (Split-Path ([string]$target) -Leaf)
}

function Get-UserDataMarker { Join-Path $UserData "starts.log" }

function Dump-ApplyLog {
    if (Test-Path $ApplyLog) { Get-Content $ApplyLog | ForEach-Object { Write-Diag $_ } }
}

# ------------------------------------------------------------------ feed helpers
function New-PayloadZip([string]$VersionDirName) {
    $source = Join-Path $InstallRoot "versions/$VersionDirName"
    $version = $VersionDirName.Substring(0, $VersionDirName.LastIndexOf("+"))
    $zipName = "Floe-Agent-$version-x64.payload.zip"
    $zipPath = Join-Path $ServerRoot $zipName
    if (Test-Path $zipPath) { Remove-Item $zipPath -Force }
    [System.IO.Compression.ZipFile]::CreateFromDirectory($source, $zipPath, "Optimal", $false)
    return $zipPath
}

function ConvertTo-UnsignedFeed([array]$Releases) {
    $releaseObjects = foreach ($r in $Releases) {
        $version = [string]$r.Version
        $payloadName = "Floe-Agent-$version-x64.payload.zip"
        $payloadPath = Join-Path $ServerRoot $payloadName
        Assert-True (Test-Path $payloadPath) "payload $payloadName missing in server root"
        $useRedirect = $false
        if ($r.ContainsKey("UseRedirect")) { $useRedirect = [bool]$r.UseRedirect }
        $payloadUrl = "http://127.0.0.1:$($script:Port)/$payloadName"
        if ($useRedirect) { $payloadUrl = "http://127.0.0.1:$($script:Port)/redirect/$payloadName" }
        [ordered]@{
            version   = $version
            build     = [int]$r.Build
            notes     = "test release $version build $([int]$r.Build)"
            artifacts = [ordered]@{
                payload = [ordered]@{
                    name   = $payloadName
                    url    = $payloadUrl
                    size   = (Get-Item $payloadPath).Length
                    sha256 = (Get-FileHash -Algorithm SHA256 $payloadPath).Hash.ToLowerInvariant()
                }
            }
        }
    }
    return [ordered]@{
        schema     = 1
        identity   = "Floe.Agent"
        channel    = "preview"
        arch       = "x64"
        releasedAt = "2026-01-01T00:00:00Z"
        releases   = $releaseObjects
    }
}

function Invoke-SignFeed([string]$UnsignedPath, [string]$OutPath, [string]$Seed) {
    # The raw 32-byte seed goes to sign.py stdin through a process stream;
    # it never passes through the PowerShell pipeline.
    $startInfo = [System.Diagnostics.ProcessStartInfo]::new()
    $startInfo.FileName = $Python
    $startInfo.ArgumentList.Add((Join-Path $Workspace "sign.py"))
    $startInfo.ArgumentList.Add("--feed")
    $startInfo.ArgumentList.Add($UnsignedPath)
    $startInfo.ArgumentList.Add("--out")
    $startInfo.ArgumentList.Add($OutPath)
    $startInfo.UseShellExecute = $false
    $startInfo.RedirectStandardInput = $true
    $startInfo.RedirectStandardOutput = $true
    $startInfo.RedirectStandardError = $true
    $startInfo.CreateNoWindow = $true

    $process = [System.Diagnostics.Process]::Start($startInfo)
    $seedBytes = [byte[]](Get-Content $Seed -AsByteStream -ReadCount 0)
    $process.StandardInput.BaseStream.Write($seedBytes, 0, $seedBytes.Length)
    $process.StandardInput.BaseStream.Close()
    $stdout = $process.StandardOutput.ReadToEnd()
    $stderr = $process.StandardError.ReadToEnd()
    $process.WaitForExit()
    return @{ ExitCode = $process.ExitCode; Output = ($stdout + $stderr).Trim() }
}

function Publish-SignedFeed([array]$Releases) {
    $unsigned = Join-Path $WorkDir "preview.unsigned.json"
    (ConvertTo-UnsignedFeed $Releases | ConvertTo-Json -Depth 8) |
        Set-Content -Path $unsigned -Encoding utf8NoBom
    $signed = Join-Path $ServerRoot "preview.json"
    $result = Invoke-SignFeed -UnsignedPath $unsigned -OutPath $signed -Seed $SeedPath
    Assert-True ($result.ExitCode -eq 0) "sign.py failed: $($result.Output)"
    return $signed
}

function Publish-RawFeed([array]$Releases, [string]$Channel = "preview", [string]$Seed = $SeedPath) {
    # Signs without sign.py validation to forge wrong-channel / wrong-key feeds.
    $unsigned = Join-Path $WorkDir "raw.unsigned.json"
    (ConvertTo-UnsignedFeed $Releases | ConvertTo-Json -Depth 8) |
        Set-Content -Path $unsigned -Encoding utf8NoBom
    $signed = Join-Path $ServerRoot "preview.json"
    $py = @'
import base64, json, sys
from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey
feed_in, feed_out, seed_path, channel = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4]
feed = json.load(open(feed_in, encoding="utf-8"))
feed["channel"] = channel
signed = json.dumps(feed, sort_keys=True, separators=(",", ":"), ensure_ascii=False).encode("utf-8")
seed = open(seed_path, "rb").read()
key = Ed25519PrivateKey.from_private_bytes(seed[:32])
envelope = {"signed": base64.b64encode(signed).decode(),
            "signature": {"alg": "Ed25519", "keyId": "floe-windows-preview-1",
                          "publicKey": base64.b64encode(key.public_key().public_bytes_raw()).decode(),
                          "sig": base64.b64encode(key.sign(signed)).decode()}}
open(feed_out, "w", encoding="utf-8").write(json.dumps(envelope, indent=2) + "\n")
'@
    $py | & $Python - $unsigned $signed $Seed $Channel
    Assert-True ($global:LASTEXITCODE -eq 0) "raw feed signing failed"
    return $signed
}

# ----------------------------------------------------------------- layout helpers
function New-BuildLayout([string]$Version, [int]$Build, [switch]$SetCurrent, [switch]$NoHealth) {
    $dirName = "$Version+$Build"
    $dest = Join-Path $InstallRoot "versions/$dirName"
    Copy-Item $HostBin $dest -Recurse -Force
    $manifest = [ordered]@{
        identity   = "Floe.Agent"
        channel    = "preview"
        arch       = "x64"
        version    = $Version
        build      = $Build
        entryPoint = "FloeAgent.exe"
    }
    ($manifest | ConvertTo-Json) | Set-Content (Join-Path $dest ".floe-install.json") -Encoding utf8NoBom
    if ($NoHealth) { New-Item -ItemType File -Path (Join-Path $dest "behavior.nohealth") | Out-Null }
    if ($SetCurrent -and $IsWindows) {
        $link = Join-Path $InstallRoot "current"
        if (Test-Path $link) { Remove-Item $link -Recurse -Force -Confirm:$false }
        New-Item -ItemType Junction -Path $link -Target $dest | Out-Null
    }
    return $dirName
}

function Reset-Install([string]$Version = "1.0.0-preview.1", [int]$Build = 1) {
    if (Test-Path $InstallRoot) { Remove-Item $InstallRoot -Recurse -Force -Confirm:$false }
    New-Item -ItemType Directory -Force -Path $InstallRoot | Out-Null
    New-BuildLayout -Version $Version -Build $Build -SetCurrent | Out-Null
    # Non-Windows: no junction - ResolveInstalled falls back to the single
    # version directory, so feed-level scenarios still run.
}

function Install-AndApply {
    $result = Invoke-HostCommand @("install")
    Assert-True ($result.ExitCode -eq 0) "install command failed: $($result.Output -join ' | ')"
}

# ------------------------------------------------------------------- scenarios
function Scenario-NoUpdateForCurrentBuild {
    Reset-Install
    Publish-SignedFeed @(@{ Version = "1.0.0-preview.1"; Build = 1 }) | Out-Null
    $result = Invoke-HostCommand @("check")
    Assert-True ($result.ExitCode -eq 0) "check exit: $($result.Output -join ' | ')"
    Assert-True (($result.Output -join "`n") -match "CURRENT") "expected CURRENT, got: $($result.Output -join ' | ')"
}

function Scenario-UpgradeTwoBuilds {
    Reset-Install
    New-BuildLayout -Version "1.0.0-preview.2" -Build 2 | Out-Null
    New-PayloadZip "1.0.0-preview.2+2" | Out-Null
    Publish-SignedFeed @(@{ Version = "1.0.0-preview.2"; Build = 2 }) | Out-Null

    $check = Invoke-HostCommand @("check")
    Assert-True (($check.Output -join "`n") -match "UPDATE:1.0.0-preview.2") "expected update offer, got: $($check.Output -join ' | ')"

    Install-AndApply
    $ok = Wait-Condition { (Get-CurrentName) -eq "1.0.0-preview.2+2" } 60
    if (-not $ok) { Dump-ApplyLog }
    Assert-True $ok "current did not switch to build 2 (now: $(Get-CurrentName))"

    $state = Get-Content $StatePath -Raw | ConvertFrom-Json
    Assert-True ($state.phase -eq "Confirmed") "expected Confirmed state, got $($state.phase)"
    Assert-True (Test-Path (Join-Path $InstallRoot "versions/1.0.0-preview.1+1")) "previous build 1 must be kept right after switch"
    Assert-True (Test-Path (Get-UserDataMarker)) "user data marker must exist after upgrade"
}

function Scenario-SecondUpgradePrunesOld {
    Reset-Install
    New-BuildLayout -Version "1.0.0-preview.2" -Build 2 | Out-Null
    New-BuildLayout -Version "1.0.0-preview.3" -Build 3 | Out-Null
    New-PayloadZip "1.0.0-preview.3+3" | Out-Null
    Publish-SignedFeed @(@{ Version = "1.0.0-preview.3"; Build = 3 }) | Out-Null

    Install-AndApply
    $ok = Wait-Condition {
        (Get-CurrentName) -eq "1.0.0-preview.3+3" -and
        -not (Test-Path (Join-Path $InstallRoot "versions/1.0.0-preview.1+1"))
    } 60
    if (-not $ok) { Dump-ApplyLog }
    Assert-True ((Get-CurrentName) -eq "1.0.0-preview.3+3") "expected current=build 3, got $(Get-CurrentName)"
    Assert-True (-not (Test-Path (Join-Path $InstallRoot "versions/1.0.0-preview.1+1"))) "build 1 must be pruned after second confirmed upgrade"
    Assert-True (Test-Path (Join-Path $InstallRoot "versions/1.0.0-preview.2+2")) "previous build 2 must be kept"
}

function Scenario-RollbackOnFailedHealth {
    Reset-Install -Version "1.0.0-preview.2" -Build 2
    New-BuildLayout -Version "1.0.0-preview.3" -Build 3 -NoHealth | Out-Null
    New-PayloadZip "1.0.0-preview.3+3" | Out-Null
    Publish-SignedFeed @(@{ Version = "1.0.0-preview.3"; Build = 3 }) | Out-Null

    Install-AndApply
    $ok = Wait-Condition {
        $state = Get-Content $StatePath -Raw | ConvertFrom-Json
        (Get-CurrentName) -eq "1.0.0-preview.2+2" -and $state.phase -eq "RolledBack"
    } 90
    if (-not $ok) { Dump-ApplyLog }
    Assert-True ((Get-CurrentName) -eq "1.0.0-preview.2+2") "rollback must restore build 2 (now: $(Get-CurrentName))"
    $state = Get-Content $StatePath -Raw | ConvertFrom-Json
    Assert-True ($state.phase -eq "RolledBack") "expected RolledBack state, got $($state.phase)"

    $ok2 = Wait-Condition { -not (Test-Path (Join-Path $InstallRoot "versions/1.0.0-preview.3+3")) } 30
    if (-not $ok2) { Dump-ApplyLog }
    Assert-True $ok2 "failed build 3 directory must be cleaned by startup recovery"
    Assert-True (Test-Path (Get-UserDataMarker)) "user data must survive rollback"
}

function Scenario-TamperedPayloadRefused {
    Reset-Install -Version "1.0.0-preview.2" -Build 2
    New-BuildLayout -Version "1.0.0-preview.3" -Build 3 | Out-Null
    New-PayloadZip "1.0.0-preview.3+3" | Out-Null
    Publish-SignedFeed @(@{ Version = "1.0.0-preview.3"; Build = 3 }) | Out-Null

    # Tamper with the served payload after the feed was signed.
    $zip = Join-Path $ServerRoot "Floe-Agent-1.0.0-preview.3-x64.payload.zip"
    $bytes = [byte[]](Get-Content $zip -AsByteStream -ReadCount 0)
    $bytes[$bytes.Length - 1] = $bytes[$bytes.Length - 1] -bxor 0xFF
    Set-Content -Path $zip -Value $bytes -AsByteStream

    $install = Invoke-HostCommand @("install")
    Assert-True ($install.ExitCode -ne 0) "tampered payload must fail the install"
    Assert-True (($install.Output -join "`n") -match "PayloadIntegrityException|hash") "expected hash failure, got: $($install.Output -join ' | ')"
    Assert-True ((Get-CurrentName) -eq "1.0.0-preview.2+2") "current must stay on build 2 after tamper"
    Assert-True (-not (Test-Path (Join-Path $InstallRoot "versions/1.0.0-preview.3+3"))) "staged tampered build must never be promoted"
}

function Scenario-BadSignatureRefused {
    Reset-Install
    New-BuildLayout -Version "1.0.0-preview.2" -Build 2 | Out-Null
    New-PayloadZip "1.0.0-preview.2+2" | Out-Null
    Publish-RawFeed -Releases @(@{ Version = "1.0.0-preview.2"; Build = 2 }) -Seed $BadSeedPath | Out-Null

    $check = Invoke-HostCommand @("check")
    Assert-True ($check.ExitCode -ne 0) "bad signature feed must be refused"
    Assert-True (($check.Output -join "`n") -match "pinned update key") "expected pinned-key refusal, got: $($check.Output -join ' | ')"
}

function Scenario-WrongChannelRefused {
    Reset-Install
    New-BuildLayout -Version "1.0.0-preview.2" -Build 2 | Out-Null
    New-PayloadZip "1.0.0-preview.2+2" | Out-Null
    Publish-RawFeed -Releases @(@{ Version = "1.0.0-preview.2"; Build = 2 }) -Channel "beta" | Out-Null

    $check = Invoke-HostCommand @("check")
    Assert-True ($check.ExitCode -ne 0) "wrong-channel feed must be refused"
    Assert-True (($check.Output -join "`n") -match "channel") "expected channel refusal, got: $($check.Output -join ' | ')"
}

function Scenario-MonotonicGuard {
    Reset-Install -Version "1.0.0-preview.2" -Build 2
    New-PayloadZip "1.0.0-preview.2+2" | Out-Null
    Publish-SignedFeed @(@{ Version = "1.0.0-preview.2"; Build = 2 }) | Out-Null

    $check = Invoke-HostCommand @("check")
    Assert-True ($check.ExitCode -eq 0) "monotonic guard check failed: $($check.Output -join ' | ')"
    Assert-True (($check.Output -join "`n") -match "CURRENT") "equal build must offer nothing, got: $($check.Output -join ' | ')"
}

function Scenario-RedirectedPayload {
    Reset-Install
    New-BuildLayout -Version "1.0.0-preview.2" -Build 2 | Out-Null
    New-PayloadZip "1.0.0-preview.2+2" | Out-Null
    Publish-SignedFeed @(@{ Version = "1.0.0-preview.2"; Build = 2; UseRedirect = $true }) | Out-Null

    Install-AndApply
    $ok = Wait-Condition { (Get-CurrentName) -eq "1.0.0-preview.2+2" } 60
    if (-not $ok) { Dump-ApplyLog }
    Assert-True $ok "redirected payload must install (now: $(Get-CurrentName))"
}

function Scenario-SignerRefusesKeyMismatch {
    Reset-Install
    New-BuildLayout -Version "1.0.0-preview.2" -Build 2 | Out-Null
    New-PayloadZip "1.0.0-preview.2+2" | Out-Null
    $unsigned = Join-Path $WorkDir "mismatch.unsigned.json"
    (ConvertTo-UnsignedFeed @(@{ Version = "1.0.0-preview.2"; Build = 2 }) | ConvertTo-Json -Depth 8) |
        Set-Content $unsigned -Encoding utf8NoBom
    $out = Join-Path $WorkDir "mismatch.signed.json"
    if (Test-Path $out) { Remove-Item $out -Force }
    $result = Invoke-SignFeed -UnsignedPath $unsigned -OutPath $out -Seed $BadSeedPath
    Assert-True ($result.ExitCode -eq 2) "sign.py must exit 2 on key mismatch, got $($result.ExitCode): $($result.Output)"
    Assert-True (-not (Test-Path $out)) "sign.py must not write output on key mismatch"
}

function Scenario-PreservationAcrossUninstall {
    Reset-Install
    $run = Invoke-HostCommand @("run")
    Assert-True ($run.ExitCode -eq 0) "startup run failed: $($run.Output -join ' | ')"
    $marker = Get-UserDataMarker
    Assert-True (Test-Path $marker) "user data marker must exist after startup"
    $settings = Join-Path $UserData "important.settings"
    Set-Content $settings "do-not-delete" -Encoding utf8NoBom

    # Simulate the uninstaller's owned cleanup: remove the install root.
    Remove-Item $InstallRoot -Recurse -Force -Confirm:$false
    Assert-True (Test-Path $marker) "user data must survive uninstall of the install root"
    Assert-True ((Get-Content $settings -Raw) -match "do-not-delete") "user data content must be intact"
}

# ------------------------------------------------------------------------- main
try {
    Write-Info "repo: $RepoRoot"
    Write-Info "work: $WorkDir"

    Write-Info "copying Updates tree to workspace"
    Copy-Item $UpdatesSrc $Workspace -Recurse -Force
    foreach ($junk in @("bin", "obj", "out")) {
        Get-ChildItem $Workspace -Recurse -Directory -Filter $junk -ErrorAction SilentlyContinue |
            Remove-Item -Recurse -Force -Confirm:$false
    }

    Write-Info "generating ephemeral pinned keys (tests only)"
    & $Python (Join-Path $Workspace "tools/gen_key.py") --seed-out $SeedPath --public-key-out (Join-Path $Workspace "public.key") | Out-Null
    Assert-True ($global:LASTEXITCODE -eq 0) "gen_key.py failed"
    & $Python (Join-Path $Workspace "tools/gen_key.py") --seed-out $BadSeedPath --public-key-out (Join-Path $WorkDir "public-b.key") | Out-Null
    Assert-True ($global:LASTEXITCODE -eq 0) "gen_key.py (second key) failed"

    Write-Info "publishing test host (library compiles against the ephemeral pinned key)"
    Push-Location $Workspace
    try {
        & $DotNet publish tests/FloeTestHost -c Release -o $HostBin --nologo | ForEach-Object { Write-Diag "$_" }
        Assert-True ($global:LASTEXITCODE -eq 0) "dotnet publish failed"
    }
    finally { Pop-Location }

    New-Item -ItemType Directory -Force -Path $ServerRoot | Out-Null
    $listener = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0)
    $listener.Start()
    $script:Port = ($listener.LocalEndpoint).Port
    $listener.Stop()
    Write-Info "loopback fixture on 127.0.0.1:$($script:Port)"

    $env:FLOE_TEST_INSTALL_ROOT = $InstallRoot
    $env:FLOE_TEST_FEED_URL = "http://127.0.0.1:$($script:Port)/preview.json"
    $env:FLOE_TEST_HEALTH_TIMEOUT_MS = "4000"

    $server = Start-Process -PassThru -WindowStyle Hidden `
        -RedirectStandardOutput (Join-Path $WorkDir "server.out.log") `
        -RedirectStandardError (Join-Path $WorkDir "server.err.log") `
        -FilePath $Python -ArgumentList @((Join-Path $Workspace "tools/testserver.py"), "--root", $ServerRoot, "--port", "$($script:Port)")
    try {
        $ready = Wait-Condition {
            try {
                $response = Invoke-WebRequest "http://127.0.0.1:$($script:Port)/" -TimeoutSec 1
                $response.StatusCode -eq 200
            }
            catch { $false }
        } 15 200
        Assert-True $ready "fixture server did not start"

        $scenarios = [ordered]@{
            "NoUpdateForCurrentBuild"     = { Scenario-NoUpdateForCurrentBuild }
            "UpgradeTwoBuilds"            = { if ($IsWindows) { Scenario-UpgradeTwoBuilds } else { Add-Result "UpgradeTwoBuilds" "SKIP" "junction apply is Windows-only" } }
            "SecondUpgradePrunesOld"      = { if ($IsWindows) { Scenario-SecondUpgradePrunesOld } else { Add-Result "SecondUpgradePrunesOld" "SKIP" "junction apply is Windows-only" } }
            "RollbackOnFailedHealth"      = { if ($IsWindows) { Scenario-RollbackOnFailedHealth } else { Add-Result "RollbackOnFailedHealth" "SKIP" "junction apply is Windows-only" } }
            "TamperedPayloadRefused"      = { if ($IsWindows) { Scenario-TamperedPayloadRefused } else { Add-Result "TamperedPayloadRefused" "SKIP" "junction apply is Windows-only" } }
            "BadSignatureRefused"         = { Scenario-BadSignatureRefused }
            "WrongChannelRefused"         = { Scenario-WrongChannelRefused }
            "MonotonicGuard"              = { Scenario-MonotonicGuard }
            "RedirectedPayload"           = { if ($IsWindows) { Scenario-RedirectedPayload } else { Add-Result "RedirectedPayload" "SKIP" "junction apply is Windows-only" } }
            "SignerRefusesKeyMismatch"    = { Scenario-SignerRefusesKeyMismatch }
            "PreservationAcrossUninstall" = { Scenario-PreservationAcrossUninstall }
        }

        foreach ($name in $scenarios.Keys) {
            try {
                $scenario = $scenarios[$name]
                & $scenario
                $recorded = $false
                foreach ($r in $script:Results) { if ($r.Name -eq $name) { $recorded = $true; break } }
                if (-not $recorded) { Add-Result $name "PASS" "" }
            }
            catch {
                Add-Result $name "FAIL" "$_"
            }
        }
    }
    finally {
        if ($server -and -not $server.HasExited) { $server.Kill() }
        Remove-Item Env:FLOE_TEST_INSTALL_ROOT, Env:FLOE_TEST_FEED_URL, Env:FLOE_TEST_HEALTH_TIMEOUT_MS -ErrorAction SilentlyContinue
    }
}
catch {
    Add-Result "SETUP" "FAIL" "$_"
}

Write-Host ""
Write-Host "=== summary ==="
$script:Results | Format-Table -AutoSize
$failed = @($script:Results | Where-Object Status -eq "FAIL")
$passed = @($script:Results | Where-Object Status -eq "PASS")
$skipped = @($script:Results | Where-Object Status -eq "SKIP")
Write-Host ("passed: {0}, failed: {1}, skipped: {2}" -f $passed.Count, $failed.Count, $skipped.Count)
Write-Host "workdir: $WorkDir (kept for inspection)"
exit $(if ($failed.Count -gt 0) { 1 } else { 0 })
