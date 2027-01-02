# Floe Agent for Windows 1.0.6 · Build 15

## 简体中文

- 普通任务不再按工具调用总次数停止。修改超过 128 个文件或分多次读取长输出时，只要有进展就能继续。
- 与 iPad 共用循环检测。相同操作连续两次得到相同结果时，Floe 提醒模型换个方法。第三次仍无进展，或持续在两种操作间空转时，Floe 会要求模型说明已完成的工作和卡住的原因。
- 上下文不足时优先保留原始指令和近期工具结果。模型本身的上下文限制、取消操作和审批规则仍然有效。

手动升级请先从托盘退出 Floe。下载 Floe-Agent-Setup-1.0.6-x64.exe 和同名 .sha256，用 PowerShell 的 Get-FileHash 核对。安装器没有 Authenticode 签名，Windows 可能提示未知发布者。也可在应用内检查更新。

## English

- Ordinary tasks can continue beyond 128 file edits or many pages of output. There is no fixed total tool call limit.
- Windows now uses the iPad loop detector. Two identical attempts with the same result prompt a change of approach. A third unchanged attempt or a persistent alternating loop prompts a summary of progress and blockers.
- When space runs low, Floe prioritizes the original instructions and recent tool results. Model context limits, cancellation and approval rules still apply.

Quit Floe from the tray before a manual upgrade. Download Floe-Agent-Setup-1.0.6-x64.exe and its .sha256 file and compare with Get-FileHash in PowerShell. Setup has no Authenticode signature. Windows may show an unknown publisher. You can also check for updates in Floe.
