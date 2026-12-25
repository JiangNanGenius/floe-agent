# Floe Agent for Windows 1.0.0 Preview 4

Windows 11 x64 · Build 4

## 相比 Preview 1 的更新

- 从任务中心搜索到具体消息。返回时保留筛选和阅读位置，宽窗口可以同时查看对话和文件、网页或任务进度。
- 编辑排队消息的文字时保留原附件。附件已移动或替换时，可以找回未发送的文字，再决定要添加哪些文件。
- 在画布中修改文字、调整图层位置和名称，或撤销操作。切换项目、关闭编辑器时，未保存的文档会得到保护。
- 在工具箱中使用秒表、倒计时、计算器和单位换算。还可以测量照片、整理扫描页并导出 PDF、校验文件或从图片读取二维码。
- 定时任务按 1 至 168 个整小时设置间隔。输入有误时保留原文，可修改后再保存。

## 安装和更新

首次安装请下载 `Floe-Agent-Setup-1.0.0-preview.4-x64.exe` 和同名的 `.sha256` 文件，用 PowerShell 的 `Get-FileHash` 核对 SHA-256。安装程序尚无 Authenticode 签名，Windows 可能提示未知发布者。无法确认来源或摘要不一致时请勿运行。

从 Preview 1 可直接升级，无需安装中间版本。当前先提供安装包，应用内尚不能检查到 Preview 4。升级前请从系统托盘退出 Floe Agent，再运行上方的安装程序。ZIP 供更新器使用。

## What's new since Preview 1

- Search for a message in Task Center and return to your filters and reading position. On wider screens, keep files, web pages or task progress beside the conversation.
- Edit a queued message without replacing its attachments. If a file moves or changes, recover the unsent text and choose which files to attach.
- Edit canvas text, move or rename layers, and undo changes. Unsaved documents are protected when switching projects or closing the editor.
- Use the stopwatch, countdown timers, calculator and unit converter in Toolbox. Measure photos, arrange scanned pages into a PDF, verify files or read QR codes from images.
- Schedule tasks at intervals of 1 to 168 whole hours. Invalid input stays visible so you can correct it before saving.

## Installation and updates

For a new installation, download `Floe-Agent-Setup-1.0.0-preview.4-x64.exe` and its matching `.sha256` file. Check the SHA-256 digest with `Get-FileHash` in PowerShell. Setup has no Authenticode signature, so Windows may show an unknown publisher warning. Do not run it if you cannot verify the source or the digest differs.

You can upgrade directly from Preview 1. Preview 4 is available through Setup first and does not yet appear in the in-app update check. To upgrade, quit Floe Agent from the system tray and run Setup. The ZIP is for the updater.
