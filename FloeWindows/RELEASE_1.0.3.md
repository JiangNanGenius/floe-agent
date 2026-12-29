# Floe Agent for Windows 1.0.3 · Build 12

Windows 11 x64

## 中文

- 在「设置 → 模型供应商」中可分别获取模型列表和测试模型调用。服务不开放列表时，可直接填写模型 ID。测试调用只发送一条短消息，不发送聊天记录或调用工具，可能产生费用。
- 修复无需密钥的模型服务收到空认证头，以及 Anthropic 自定义地址包含子路径或以 /v1 结尾时路径错误的问题。普通任务不再强制要求模型一次输出最多 16,384 个词元。
- 长回复可在原会话中查看。模型达到长度上限或回复中断时，界面会标明已收到的内容。查看历史不会重新执行任务。
- 从其他应用返回时，文件预览会核对原件。保存 Office 冲突副本后，如无法确认新文件，编辑器会保留修改并提示先检查副本。定时任务启动失败时，不会把同名任务的旧结果当作本次结果。

手动升级前请从系统托盘退出 Floe Agent，使用原 Windows 账户安装，无需卸载旧版。下载安装包 Floe-Agent-Setup-1.0.3-x64.exe 和同名的 .sha256 文件，通过 PowerShell 的 Get-FileHash 核对摘要。安装包没有 Authenticode 签名，Windows 可能提示未知发布者。来源或摘要不符时请勿运行。

## English

- In Settings → Model providers, you can fetch models or test a model call separately. If the list is unavailable, enter the model ID manually. A test sends one short message without chat history or tools. Your provider may charge for it.
- Fixed empty authentication headers for providers that need no key and incorrect Anthropic routes for custom paths or URLs ending in /v1. Regular tasks no longer request a fixed 16,384-token output limit.
- Read long replies in the original conversation. The app labels replies that hit a model limit or were interrupted. Reading history does not run the task again.
- File previews check the original file when you return from another app. If the editor cannot verify a newly saved Office copy after a conflict, it keeps your edits and asks you to check the copy. A scheduled task that fails to start no longer points to an earlier result from a task with the same name.

For a manual upgrade, quit Floe Agent from the system tray and install under the same Windows account. Leave the previous installation in place. Download Floe-Agent-Setup-1.0.3-x64.exe and its matching .sha256 file. Verify the digest with Get-FileHash in PowerShell. The installer has no Authenticode signature and Windows may show an unknown publisher warning. Do not run it if the source or digest does not match.
