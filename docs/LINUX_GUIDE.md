<!-- docs-updated: 2026-12-24 -->
# Choose a Linux environment

[简体中文](LINUX_GUIDE.zh-CN.md) · [Public downloads](PUBLIC_DOWNLOADS.md)

As of 24 December 2026, the public downloads list has no verified standalone Linux desktop or CLI installer. These instructions cover environments in released clients. Mobile runtime components and images belong to their respective apps.

## 1. Find where the task runs

- **iPhone or iPad** — Open the local terminal and Linux chapter of the [manual](USER_GUIDE.md). Prepare the shared runtime when prompted and check the workspace in the target task.
- **Android** — Install the Full APK using the [setup guide](ANDROID_GUIDE.md). Finish runtime setup, open the terminal in the intended project and wait for initial sync.
- **Windows 11 x64** — WSL in the [public preview](WINDOWS_GUIDE.md) requires an installed distribution. Run `wsl --list --verbose` in PowerShell. If none appears, finish setup according to your device policy.
- **Mac** — The [Mac app](MAC_GUIDE.md) runs native commands. If a project requires Linux, first check the target host and path.

## 2. Check without writing

In the target terminal, use uname to check the system and architecture, pwd for the current folder and ls for filenames.

```sh
uname -sm
pwd
ls -A
```

If a file is missing, check the project and mounted folder. Wait for Android sync or confirm you entered the intended WSL distribution on Windows. Verify the path before writing files.
