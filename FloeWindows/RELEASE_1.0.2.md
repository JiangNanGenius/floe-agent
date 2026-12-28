# Floe Agent for Windows 1.0.2 · Build 11

Windows 11 x64

## 中文

手机交办的任务如果在电脑首次刷新时未能启动，现在会保留接单记录，并在原任务里说明启动失败。重新连接后查看这条记录不会重复执行任务。已完成的回复和电脑接手后的新进度也会保留。

手机上的审批卡会标明标题或操作内容是否显示不全。遇到这种情况，请在电脑上核对完整请求。手机仍可拒绝该请求。

跟进计划的子目录发生变化时，可在原授权仍有效时查看计划状态或停止计划。定时任务会区分当前设置和过去的运行记录。

在电脑上编辑文档时，如果原件已被其他程序修改，可以选择把自己的修改另存为副本。副本基于打开时的版本，不会合并外部修改。

1. 从系统托盘退出 Floe Agent，使用原 Windows 用户账户安装。
2. 下载 Floe-Agent-Setup-1.0.2-x64.exe 和同名的 .sha256 文件，用 PowerShell 的 Get-FileHash 核对 SHA-256。
3. 安装包没有 Authenticode 签名，Windows 可能提示未知发布者。若来源或摘要不符，请勿运行。

本次提供手动安装。应用内检查更新可能仍显示旧版本。

## English

If a task sent from your phone cannot start because the first refresh on your PC fails, you can now see the failure in the original task. Checking it after reconnecting won't run it again. Completed replies and later work on the PC are preserved.

Approval cards on your phone now tell you when the title or request text is cut off. Review the full request on your PC. You can still deny it on your phone.

If a folder used for follow-ups changes, you can still check or stop the plan while its original permissions remain valid. Scheduled tasks now distinguish current settings from earlier runs.

If another app changes a document while you edit it, you can save your edits as a separate copy of the version you opened. The copy does not merge outside changes.

1. Quit Floe Agent from the system tray. Install using the same Windows account.
2. Download Floe-Agent-Setup-1.0.2-x64.exe and its matching .sha256 file. Verify the SHA-256 digest with Get-FileHash in PowerShell.
3. Setup has no Authenticode signature. Windows may show an unknown publisher warning. Do not run it if you cannot verify the source or the digest differs.

Install this version manually. The in-app update check may still show an older release.
