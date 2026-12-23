# Windows preview channel

The app reads the [signed feed](https://raw.githubusercontent.com/JiangNanGenius/floe-agent/main/FloeWindows/feed/preview.json) and verifies it with the public key embedded in the updater. Publish the release assets and verify the staged signature and public downloads before changing this file. Each release needs a higher build number and a new tag.

## 1.0.0-preview.1 · Build 1 · 2026-12-23

[Windows release](https://github.com/JiangNanGenius/floe-agent/releases/tag/floe-windows-v1.0.0-preview.1) · [source](https://github.com/JiangNanGenius/floe-agent/commit/3abdc28dc180febfc7166c9376dfbbc8299c93a2) · [Windows build and tests](https://github.com/JiangNanGenius/floe-agent/actions/runs/51267633235)

| Artifact | Bytes | SHA-256 |
| --- | ---: | --- |
| Floe-Agent-Setup-1.0.0-preview.1-x64.exe | 79709609 | `274d67ede974a9f434e3d869e97f316826a1dd5fb8f2f28908b11ed1ab11635f` |
| Floe-Agent-1.0.0-preview.1-win-x64.zip | 117797208 | `e544c05311d6424b95905b70b5ee8f3a69f636407f4b701d463aceede71909ab` |

- A GitHub-hosted Windows Server 2025 x64 runner used .NET SDK 10.0.405 and Swift 6.4.4. The workflow records the build commands, dependencies and test output. Setup installs per user and has no Authenticode signature.
- The runner passed 59 link tests, 52 host checks, 55 extension checks and 12 Swift tests. It exercised QUIC pairing, permissions, revocation, DPAPI restart and 13 Swift remote task protocol exchanges. Two optional live web checks were skipped on Windows and passed on the macOS test host.
- The installer ran silently on a clean profile. The test checked installed file hashes, launched the installed app in smoke mode, checked SQLite and loopback streaming and confirmed that uninstall preserved a user data sentinel.
- A separate test identity exercised two upgrades, failed startup recovery and rejection of modified data. The release updater assembly accepted the actual signed feed in a separate .NET harness on macOS.
- The tests did not use a physical Windows 11 PC, an iPad, live model accounts or a WSL distribution. Preview 1 is the first public build. No prior public Windows build was available for an in-place update.
