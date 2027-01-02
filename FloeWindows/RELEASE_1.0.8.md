# Floe Agent for Windows 1.0.8 · Build 17

## 简体中文

- 修复绿色版更新后从顶层启动可能重新打开旧版本的问题。无论启动目录末尾是否带反斜杠，都会打开已通过启动检查的版本。

- 绿色版解压即可使用，自动检查和手动检查更新均独立于安装版。确认更新后，新版本存放在解压目录的 `.floe-portable` 子目录。请从顶层 FloeAgent.exe 启动，移动时保留整个文件夹。
- 启动提示可直接点安装、暂时跳过或不再提醒。也可稍后运行 Floe-Portable-Setup.cmd。可以为当前用户或所有用户注册 Win + R 启动入口 FloePortable.exe 并安装 Noto Sans Mono CJK SC 字体。两种安装范围都会检查管理员权限。脚本不更改登录启动项。
- 1.0.7 及更早的旧 ZIP 请先退出托盘，将新版 ZIP 解压到新的可写文件夹。无需覆盖旧目录。安装版用户可继续在设置中检查更新。手动下载请核对同名 SHA-256 文件，安装器没有 Authenticode 签名。

## English

- Fixed a portable launch issue after updating. The top-level launcher now opens the active version with or without a trailing directory separator.

- Extract the ZIP and launch the top-level FloeAgent.exe. Portable update checks run independently of Setup. Confirmed updates stay inside the .floe-portable subfolder. Keep the whole folder together when moving it.
- Install from the startup prompt, skip, dismiss future reminders or run Floe-Portable-Setup.cmd later. Register the FloePortable.exe Run shortcut and install Noto Sans Mono CJK SC for yourself or everyone. Both choices require administrator access. Sign-in settings are unchanged.
- For ZIP versions through 1.0.7, quit from the tray and extract this ZIP to a fresh writable folder once. Installed copies can update from Settings. Check the matching SHA-256 before launching downloads. Setup has no Authenticode signature.
