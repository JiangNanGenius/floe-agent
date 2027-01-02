# Floe Agent for Windows 1.0.5 · Build 14

Windows 11 x64

## 中文

- 修复长任务在第 32 轮工具调用后直接报错的问题。每轮用户请求最多调用 128 次工具，用完后让模型根据已有结果总结进度。模型单独返回的思考内容不再作为答复显示。
- 改进多显示器和高 DPI 缩放，增大文字与矢量图标，调整输入区间距和窄窗口布局。
- 从侧栏或「更多操作」打开 Skill Hub，搜索并获取 8 项 Windows 技能，导入本地 SKILL.md，管理已安装技能与 MCP 服务器。iOS 专属目录仅供查阅。
- 全新安装默认勾选登录时启动，可在安装时或「设置 → 通用」关闭。升级保留原选择。启动时会请求 Windows 管理员权限。取消系统提示可用普通权限继续，实际权限可在「审批与权限」查看。
- 本机项目的自动审批可使用指定模型判断命令。低风险查询可直接运行，敏感或无法判断的请求交给你。**完全访问下，命令可直接使用 Floe 的 Windows 权限，影响项目外文件和系统设置。** 仍会拦截识别出的严重破坏性命令。请仅对可信任务使用完全访问。网页与远程设备的权限保持不变。

手动升级请先从托盘退出 Floe。下载 Floe-Agent-Setup-1.0.5-x64.exe 和同名 .sha256，用 PowerShell 的 Get-FileHash 核对。安装器没有 Authenticode 签名，Windows 可能提示未知发布者。也可在应用内检查更新。

## English

- Long tasks can continue past 32 tool rounds. Each turn allows up to 128 tool calls followed by a text-only request to summarize results. Separate reasoning events stay out of the answer.
- Improved per-monitor scaling, larger text and vector icons, better spacing and compact layouts.
- Open Skill Hub from the sidebar or More actions. Find and enable eight Windows skills, import local SKILL.md files and manage installed skills and MCP servers. The iOS catalog is read-only.
- New installations offer startup at sign-in, selected by default. Change this in Setup or General settings. Upgrades retain your choice. Floe requests Windows administrator access at startup. Cancel to use standard access. Check the effective permissions in Approvals.
- Auto approval can use your chosen reviewer for local project commands. Routine queries run directly. Sensitive or inconclusive requests return to you. **Full access lets commands run with Floe’s current privileges and affect files outside the project and system settings.** Recognized destructive commands remain blocked. Use Full access only for trusted tasks. Web and remote access rules are unchanged.

Quit Floe from the tray before a manual upgrade. Download Floe-Agent-Setup-1.0.5-x64.exe and its .sha256 file and compare with Get-FileHash in PowerShell. Setup has no Authenticode signature. Windows may show an unknown publisher. You can also check for updates in Floe.
