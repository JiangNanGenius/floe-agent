# Floe.Windows.Updates

Signed self-update system and NSIS setup for the **Floe Agent Windows**
(1.0.8, build 17, Windows 11 x64, user-level, no elevation, no
Authenticode).

Trust model: one fixed public feed serves a **single signed envelope**
(Ed25519, RFC 8032). The pinned public key lives in `public.key`
(base64 raw 32 bytes) beside this file and is **compiled into**
`Floe.Windows.Updates.dll` — the only trust root. A feed that does not
verify, repeat the pinned product identity (`Floe.Agent` / `preview` /
`x64`), and pass monotonic build ordering is refused, never ignored.

## Automatic source selection

The default feed tries raw GitHub first. On a transport failure or HTTP
404, 408, 429 or 5xx, the updater requests the same file and branch via
GitHub Contents. A failed release download can resolve the same tag and
asset through the Releases API. The signed URL, name, size and SHA-256
must match the metadata before fetching the numeric asset ID. Both routes
enforce the same redirect policy, signature, build version and staged hash.
Cancellation, access denial, a rejected redirect or integrity failure ends
the attempt. Both paths depend on GitHub availability and API quotas.

## Layout (per user)

The following are defaults. Setup remembers the chosen program directory in the current user's uninstall entry. For unattended installs, put an unquoted `/D=<absolute local path>` last. The application resolves updates from the active installation. A move verifies the new junction, executable and indexed file hashes before retiring the prior build.

The application keeps its work folder location in `%LOCALAPPDATA%\FloeAgent\location.json`. A separate, user-requested work folder move runs before the database opens on a normal startup. Update health checks defer that move.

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
feed, checks the ZIP digest again while holding the file open and extracts to a new directory, swaps the `current` junction,
launches the new build with `--floe-update-health <switchId>`, waits for
`StartupHealth.NotifyReady`, and on timeout **rolls back durably**: previous
junction restored, failed build removed by the next startup recovery, state
recorded in `updates/state.json` (`Confirmed` / `RolledBack`). Pruning keeps
only current + previous versions and only touches well-formed
`version+build` directories.

## Build and verification

Use the [Windows workflow](../../.github/workflows/windows-preview.yml) for packaging and the [release instructions](../README.md) for publication. The installer and update ZIP come from the same self-contained application.

Run `python FloeWindows/Qualification/ota.py` from the repository with .NET 10, Python and cryptography installed. This creates a disposable copy of the library with its own temporary test pin. It tests signed feeds, wrong-key and wrong-channel refusal, and a modified payload. On Windows it also checks redirect handling, two successive application upgrades, version pruning, failed-start rollback and data retention. The installed desktop app is checked separately by `Packaging/package.ps1`.

## Portable ZIP

A flat extraction uses its own manifest. The root executable resolves the active version in
`.floe-portable/versions` through a relative version pointer. The signed download, recheck,
health signal and rollback are shared with Setup. The original files remain the first rollback target.
The optional registration script is independent of checking for or applying an update.
