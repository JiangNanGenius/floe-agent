# Floe Agent for Windows 1.0.4 · Build 13

Windows 11 x64

## 中文

- 安装时可选本机空目录，支持中文和空格。更换安装位置会先验证新版，成功后再清理旧程序。升级前请从系统托盘退出 Floe Agent。
- 在「设置 → 数据与存储」选择工作总目录。重启后一起迁移会话、已保存附件、任务文件和常用依赖缓存。自选项目和外部原件留在原位置。请预留两份数据的空间。
- 在「模型供应商」搜索并批量添加模型。刷新失败保留原列表。可设置上下文、最大输出、思考强度、是否省略思考参数，也可停用模型或从主列表隐藏。隐藏的模型仍可用于审批。
- 「审批与权限」支持询问、自动审批和完全访问。自动审批仅在授权的本机项目内处理符合条件的文本变更，低风险可直接执行，仓库内的合格变更交给指定审批模型。判断失败或风险较高时仍需确认。完全访问需二次确认，可设置独立密码。命令及远程和网页写入仍需确认。
- 可继续中断的回复、查找会话内容、定位生成的文件、重新打开最近项目。改进了窄窗口操作、设备连接状态、网页任务结果定位和本机诊断。

手动安装请下载 Floe-Agent-Setup-1.0.4-x64.exe 和同名的 .sha256 文件，使用 PowerShell 的 Get-FileHash 核对。安装器没有 Authenticode 签名，Windows 可能提示未知发布者。请确认来源和摘要后再运行。也可在应用内检查更新。

## English

- Choose an empty local installation folder, including paths containing spaces and Chinese characters. Setup verifies the new copy before retiring the previous installation. Quit Floe Agent from the tray before upgrading.
- Under Settings → Data and storage, choose a work folder for conversations, saved attachments, task files and common dependency caches. The move takes place at restart. Keep both drives connected with room for both copies. Selected projects and external originals stay in place.
- Search and add several models at once. A failed refresh keeps the previous list. Set context and output limits, reasoning effort and parameter omission. Disable a profile or hide it from the main picker. Hidden models remain available for review.
- Choose Ask, Auto approval or Full access. Only eligible text edits in authorized local projects qualify for automatic handling. Routine edits can proceed directly. Eligible repository edits use your chosen reviewer. Higher risk and inconclusive reviews require confirmation. Full access needs a second confirmation and supports an optional app password. Commands and remote or web writes still require confirmation.
- Resume interrupted answers, find messages and generated files, and reopen recent projects. Improvements cover compact windows, device status, web task results and local diagnostics.

For manual setup, download Floe-Agent-Setup-1.0.4-x64.exe and its .sha256 file. Compare the digest using Get-FileHash in PowerShell. Setup has no Authenticode signature and Windows may show an unknown publisher warning. Verify the source and digest before running it. You can also check for updates in the app.
