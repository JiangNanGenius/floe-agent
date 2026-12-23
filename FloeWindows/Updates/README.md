# Floe.Windows.Updates

Signed self-update system and NSIS setup for the **Floe Agent Windows preview**
(1.0.0-preview.1, build 1, Windows 11 x64, user-level, no elevation, no
Authenticode).

Trust model: one fixed public feed serves a **single signed envelope**
(Ed25519, RFC 8032). The pinned public key lives in `public.key`
(base64 raw 32 bytes) beside this file and is **compiled into**
`Floe.Windows.Updates.dll` — the only trust root. A feed that does not
verify, repeat the pinned product identity (`Floe.Agent` / `preview` /
`x64`), and pass monotonic build ordering is refused, never ignored.

## Layout (per user)

```
%LOCALAPPDATA%\Floe Agent\
  versions\<version>+<build>\    immutable app builds (whole publish dir,
                                  incl. FloeAgent.exe + .floe-install.json)
  current                         junction -> active version dir
  updates\                        downloads, staging, state.json, apply.log
%LOCALAPPDATA%\FloeAgent\Data\    user data — never touched by setup,
                                  updater, rollback or uninstall
```

## Public API

```csharp
namespace Floe.Windows.Updates;

public sealed class Updater
{
    public Updater();                         // UpdateOptions.Default
    public Updater(UpdateOptions options);    // explicit overrides (tests)
    public Task<string?> CheckAsync(CancellationToken token);   // version or null
    public Task InstallAsync(CancellationToken token);          // stage + spawn apply
    public Task RunStartupRecoveryAsync(CancellationToken token); // call at startup
}

public sealed record UpdateOptions { /* FeedUrl, InstallRoot, Channel, Arch,
    Identity, HealthTimeout, HttpTimeout, MaxRedirects,
    AllowInsecureTransportForTesting, DownloadProgress */ }

public static class UpdateApplyMode
{
    // First statement of Main. When this process is the detached apply
    // process it performs the switch and returns true.
    public static bool TryHandleApply(string[] args, out int exitCode);
}

public static class StartupHealth
{
    public static void RegisterPendingFromCommandLine(string[] args); // startup
    public static void NotifyReady();                                 // UI is live
}

// Exceptions: UpdateException : FeedVerificationException,
//             PayloadIntegrityException, InstallLayoutException
```

Contract of `InstallAsync`: on success the caller **closes the application**.
A detached apply process (the same exe, `--floe-update-apply`) waits for the
calling PID to exit, re-authorizes the staged release against the pinned
feed, revalidates the staged directory, swaps the `current` junction,
launches the new build with `--floe-update-health <switchId>`, waits for
`StartupHealth.NotifyReady`, and on timeout **rolls back durably**: previous
junction restored, failed build removed by the next startup recovery, state
recorded in `updates/state.json` (`Confirmed` / `RolledBack`). Pruning keeps
only current + previous versions and only touches well-formed
`version+build` directories.

## Application integration sample

```csharp
using Floe.Windows.Updates;

public static class Program
{
    public static async Task<int> Main(string[] args)
    {
        // 1. Apply process mode must be first.
        if (UpdateApplyMode.TryHandleApply(args, out var applyExit))
            return applyExit;

        // 2. Normal startup wiring.
        StartupHealth.RegisterPendingFromCommandLine(args);
        var updater = new Updater();
        await updater.RunStartupRecoveryAsync(CancellationToken.None);
        // ... build your host, then once the UI is live:
        StartupHealth.NotifyReady();

        // 3. Offering updates elsewhere in the app:
        var version = await updater.CheckAsync(ct);          // null = current
        if (version is not null && userAccepted)
            await updater.InstallAsync(ct);                  // then exit the app
    }
}
```

## Coordinator build commands

Prereqs: .NET 10 SDK, NSIS 3, `python3` + `cryptography`. Private key stays
in your keychain — `sign.py` only ever reads a raw 32-byte seed from stdin.

```bash
# 0) one-time: create public.key (base64 raw 32B public key) beside Updates.csproj
# 1) publish the app (bundled runtime, entire publish directory)
dotnet publish FloeWindows/App -c Release -r win-x64 --self-contained true \
    -o out/publish
# 2) installer + deterministic payload + unsigned feed
pwsh FloeWindows/Updates/tools/build_installer.ps1 \
    -PublishDir out/publish -Version 1.0.0-preview.1 -Build 1 -OutDir out
# 3) sign the feed (raw 32-byte seed via stdin from the keychain controller)
python3 FloeWindows/Updates/sign.py \
    --feed out/preview.unsigned.json --out FloeWindows/feed/preview.json < seed.bin
# 4) tag floe-windows-v1.0.0-preview.1; upload BOTH out artifacts:
#      Floe-Agent-Setup-1.0.0-preview.1-x64.exe
#      Floe-Agent-1.0.0-preview.1-x64.payload.zip
```

The feed is served at the fixed URL
`https://raw.githubusercontent.com/JiangNanGenius/floe-agent/main/FloeWindows/feed/preview.json`.
Each release lists both artifacts with exact `url`/`size`/`sha256`; the
updater installs the `payload` zip, fresh users get the NSIS `installer`.

## Offline tests (Windows CI, plus feed-level checks on macOS/Linux)

```bash
pwsh FloeWindows/Updates/tests/OfflineUpgradeRollback.Tests.ps1
```

Two-build upgrade, rollback on failed health, payload tamper refusal,
bad-signature / wrong-channel refusal, monotonic guard, redirect handling,
signer key-mismatch refusal, user-data preservation. Junction scenarios run
on Windows only; the script self-skips them elsewhere.

## Honest limitations

* No Authenticode: integrity and authenticity come solely from the pinned
  Ed25519 feed + signed size/hash on every download (redirects are bounded,
  https-only, host-allowlisted).
* Rollback covers failures from application entry point onward; a build that
  crashes before `RunStartupRecoveryAsync`/`NotifyReady` cannot be recovered
  automatically (recovery runs as the first startup step by design).
* `AllowInsecureTransportForTesting` must stay `false` in the shipping app;
  it exists only so the offline fixture can serve loopback http.
