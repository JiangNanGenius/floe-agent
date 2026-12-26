# Floe Agent for Windows 1.0.1 · Build 10

Windows 11 x64

## 中文

新版安装程序会核对版本号和构建号。如果当前版本更高，安装会停止。你可以直接从 1.0.0 升级，无需卸载。

1. 从系统托盘退出 Floe Agent，使用原 Windows 用户账户安装。
2. 下载 Floe-Agent-Setup-1.0.1-x64.exe 和同名的 .sha256 文件，用 PowerShell 的 Get-FileHash 核对 SHA-256。
3. 安装包没有 Authenticode 签名，Windows 可能提示未知发布者。若来源或摘要不符，请勿运行。

本次提供手动安装。应用内检查更新可能仍显示旧版本。

## English

The new installer checks the version and build number. It stops if a newer version is already installed. You can upgrade directly from 1.0.0 without uninstalling it.

1. Quit Floe Agent from the system tray. Install using the same Windows account.
2. Download Floe-Agent-Setup-1.0.1-x64.exe and its matching .sha256 file. Verify the SHA-256 digest with Get-FileHash in PowerShell.
3. Setup has no Authenticode signature. Windows may show an unknown publisher warning. Do not run it if you cannot verify the source or the digest differs.

Install this version manually. The in-app update check may still show an older release.
