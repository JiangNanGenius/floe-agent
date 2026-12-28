<!-- docs-updated: 2026-12-29 -->
# Windows 11 x64

<a id="windows-11-x64-公开预览版"></a>

[English](WINDOWS_GUIDE.md) · [1.0.2 下载与说明](https://github.com/JiangNanGenius/floe-agent/releases/tag/floe-windows-v1.0.2) · [其他平台](PUBLIC_DOWNLOADS.zh-CN.md)

## 1. 核对安装包

1. 已安装旧版时，可在设置中检查更新，确认后才会安装。手动安装请下载 [Floe-Agent-Setup-1.0.2-x64.exe](https://github.com/JiangNanGenius/floe-agent/releases/download/floe-windows-v1.0.2/Floe-Agent-Setup-1.0.2-x64.exe) 和[对应的校验文件](https://github.com/JiangNanGenius/floe-agent/releases/download/floe-windows-v1.0.2/Floe-Agent-Setup-1.0.2-x64.exe.sha256)。ZIP 供更新器使用。
2. 在下载文件夹打开 PowerShell，依次执行下列两行。第一行计算安装包摘要，第二行显示发布者提供的摘要。

```powershell
Get-FileHash .\Floe-Agent-Setup-1.0.2-x64.exe -Algorithm SHA256
Get-Content .\Floe-Agent-Setup-1.0.2-x64.exe.sha256
```

3. 对比两行中的 64 位十六进制值，忽略大小写。不同就停止，回到发布页重新下载。安装程序没有 Authenticode 签名，Windows 可能显示未知发布者。摘要相符只能核对文件内容。无法确认来源时请勿运行。
4. 手动升级前先保存工作，从系统托盘退出 Floe Agent，再用原 Windows 账户运行安装程序。首次安装使用当前账户。卸载会保留会话和设置。

## 2. 用一个文件试跑

1. 在设置里选择服务商支持的接口，填写服务地址、模型 ID 和自己的密钥。支持 OpenAI Chat Completions、Responses 与 Anthropic Messages。先在「聊天」里发送一句短问题，确认能收到回复。
2. 新建一个空文件夹，放入一份不含敏感数据的 `brief.txt`，把它的上级文件夹关联为项目。用「计划」要求“只读 brief.txt，列出三个待核实的问题”。确认列出的内容能在原文中找到依据。
3. 需要文件时切到「执行」，要求“将问题写入新文件 review.md，保留原文”。如出现命令审批，核对目标目录、命令和写入位置。用资源管理器打开新文件，并确认原文件未变。
4. 请求失败时先核对接口类型、地址和模型 ID。能聊天但无法写文件时，检查模式和项目目录。需要 WSL 时先按 [Linux 环境指南](LINUX_GUIDE.zh-CN.md)确认发行版。

<a id="3-从手机跟进已有任务"></a>
<a id="device-link"></a>

## 3. 设备连接（Beta） · 从手机跟进任务

设备连接默认关闭。先在 Windows 新建任务，再开启设备连接、配对可信移动设备并授权。在手机上确认任务名称和主机，再查看进度、回答问题、审批、补充指令或停止。移动端找不到任务时，回到原电脑检查连接和授权。执行仍在 Windows 上，完成后回原项目核对文件。
