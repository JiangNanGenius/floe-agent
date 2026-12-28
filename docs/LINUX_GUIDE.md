<!-- docs-updated: 2026-12-29 -->
# Choose a Linux environment

[简体中文](LINUX_GUIDE.zh-CN.md) · [Public downloads](PUBLIC_DOWNLOADS.md)

**[Linux 1.1.4 · x86_64](https://github.com/JiangNanGenius/floe-agent/releases/tag/floe-linux-v1.1.4)** — Choose [Desktop](https://github.com/JiangNanGenius/floe-agent/releases/download/floe-linux-v1.1.4/floe-linux-desktop-1.1.4-x86_64.tar.gz) ([SHA-256](https://github.com/JiangNanGenius/floe-agent/releases/download/floe-linux-v1.1.4/floe-linux-desktop-1.1.4-x86_64.tar.gz.sha256)) for the graphical interface or device workflows. For command-line use alone, choose the [standalone CLI](https://github.com/JiangNanGenius/floe-agent/releases/download/floe-linux-v1.1.4/floe-linux-cli-1.1.4-x86_64.tar.gz) ([SHA-256](https://github.com/JiangNanGenius/floe-agent/releases/download/floe-linux-v1.1.4/floe-linux-cli-1.1.4-x86_64.tar.gz.sha256)). Both packages retain the `bridge` command.

**Upgrade manually.** Verify the source and SHA-256 checksum for your package. Neither package has a separate signature. Save your work, close all windows of the previous version, stop its service and back up the state directory. Keep the previous installation and extract the new package into a separate directory. Reuse the original state path and run only one version at a time.

Mobile runtime components and images belong to their respective apps. The steps below cover the environments on each platform.

## 1. Find where the task runs

- **iPhone or iPad** — Open the local terminal and Linux chapter of the [manual](USER_GUIDE.md). Prepare the shared runtime when prompted and check the workspace in the target task.
- **Android** — Install the Full APK using the [setup guide](ANDROID_GUIDE.md). Finish runtime setup, open the terminal in the intended project and wait for initial sync.
- **Windows 11 x64** — WSL in the [Windows app](WINDOWS_GUIDE.md) requires an installed distribution. Run `wsl --list --verbose` in PowerShell. If none appears, finish setup according to your device policy.
- **Mac** — The [Mac app](MAC_GUIDE.md) runs native commands. If a project requires Linux, first check the target host and path.

## 2. Check without writing

In the target terminal, use uname to check the system and architecture, pwd for the current folder and ls for filenames.

```sh
uname -sm
pwd
ls -A
```

If a file is missing, check the project and mounted folder. Wait for Android sync or confirm you entered the intended WSL distribution on Windows. Verify the path before writing files.
