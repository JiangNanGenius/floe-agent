# Floe Agent for Windows

Windows 11 x64 · 1.0.8 · Build 17

[更新内容与安装说明 · Release notes and setup](RELEASE_1.0.8.md)

[下一版桌面操作指南](../docs/DESKTOP_WORKFLOW.zh-CN.md) · [Desktop guide for the next release](../docs/DESKTOP_WORKFLOW.md)

## 安装、工作目录和审批

- 绿色版请完整解压 ZIP，双击顶层 FloeAgent.exe。在提示中直接安装启动入口和中文等宽字体，或跳过并正常使用和更新。稍后也可运行 Floe-Portable-Setup.cmd。两种范围都会检查管理员权限。旧 ZIP 请手动换新目录一次。
- 长任务可以连续处理超过 128 处修改。反复执行相同操作且没有新结果时，Floe 会先提醒模型换个方法。继续空转时，Floe 会要求模型总结进度和未完成事项。
- 改进多显示器和高 DPI 缩放，增大文字与矢量图标，调整输入区间距和窄窗口布局。
- 从侧栏或「更多操作」打开 Skill Hub，搜索并获取 8 项 Windows 技能，导入本地 SKILL.md，管理已安装技能与 MCP 服务器。iOS 专属目录仅供查阅。
- 全新安装默认勾选登录时启动，可在安装时或「设置 → 通用」关闭。升级保留原选择。启动时会请求 Windows 管理员权限。取消系统提示可用普通权限继续，实际权限可在「审批与权限」查看。

- 安装器支持选择本机空目录。迁移安装位置前，先从托盘退出 Floe。新程序和文件校验通过后才切换快捷方式并清理旧版本。安装和卸载都保留工作目录。
- 在「设置 → 数据与存储 → 更改工作目录」选择本机磁盘上的父目录。Floe 会创建独立的 `Floe Data`，下次完全退出并重新启动后迁移会话数据库、已保存附件、任务文件和缓存。迁移前可取消。默认位置是 `%LOCALAPPDATA%\FloeAgent\Data`。自选项目、外部附件原件保留原位。迁移期间请保留两份数据所需的空间，勿断开磁盘。
- 每个任务使用独立的 `Tasks` 子目录。Floe 启动的原生命令默认将常用包缓存和临时文件放到 `Cache`。项目内依赖、WSL 和另行指定路径的工具仍按各自配置写入。独立对话不会因此获得项目文件权限。
- 「模型供应商 → 添加模型」可获取和搜索模型，点选多行后一次保存。首个选项用于试调和设为默认。在线结果和预设分开标注，未提供列表的服务可以手填 ID。保存后各模型可单独编辑、停用、隐藏或删除。隐藏的模型仍能用于审批，停用后不再参与审批。
- 在模型编辑页选择上下文大小和最大输出预设，或输入准确的 token 数。上下文留空时采用目录给出的大小，未知时使用 128000。最大输出留空采用服务默认值。智能体和计划共用模型的思考强度，聊天可按会话选择。开启「省略思考参数」后不发送思考字段。
- 「审批与权限」里的默认模式仅用于新任务，也可在本机项目任务中单独选择。「询问」逐次确认项目变更。「自动审批」对可恢复的普通文本变更区分仓库内外，仓库外低风险操作可直接执行，仓库内符合条件的操作交给审批模型。模型可能收到指令、相对路径和变更内容。服务失败、没有模型或判断不明时会询问你。高风险文件变更不交给模型批准。自动审批也可判断本机项目命令，模型可能收到完整命令和相对工作路径。
- 「完全访问」需要二次确认，可设置独立的应用密码。它允许直接修改已授权本机项目文件。命令按当前 Windows 权限直接运行，可能改动项目外文件和系统设置。仍拦截已识别的严重破坏性命令。网页与设备写入仍逐次确认。可在审批页查看、撤销已保存的设备项目授权。
- 任务中用 Ctrl+F 查找，F3 和 Shift+F3 切换命中。Ctrl+Shift+A 添加附件，Ctrl+Shift+E 展开输入。完成有文件改动的任务后可直接查看改动，在「空间」打开最近的项目和文件。

## Setup, work folder and approvals

- Extract the portable ZIP to a new folder and open the top-level FloeAgent.exe. Updates work without registration. Install the optional launch alias and font from the prompt or Floe-Portable-Setup.cmd. Both scopes request administrator access. Older ZIP copies need a one-time manual upgrade.
- Long tasks can continue beyond 128 edits. When identical attempts produce no new evidence, Floe prompts the model to change approach. If the loop persists, Floe asks for a summary of progress and unfinished work.
- Improved per-monitor scaling, larger text and vector icons, better spacing and compact layouts.
- Open Skill Hub from the sidebar or More actions. Find and enable eight Windows skills, import local SKILL.md files and manage installed skills and MCP servers. The iOS catalog is read-only.
- New installations offer startup at sign-in, selected by default. Change this in Setup or General settings. Upgrades retain your choice. Floe requests Windows administrator access at startup. Cancel to use standard access. Check the effective permissions in Approvals.

Choose an empty local folder in Setup. Quit Floe from the tray before moving the installation. Setup verifies the new program and its files before switching shortcuts and retiring the old versions. Uninstall keeps your data.

In Settings → Data and storage, choose a parent folder on a local drive. Floe creates `Floe Data` on the next full restart. It moves the database, saved attachments, task files and caches together. You can cancel before restarting. The default is `%LOCALAPPDATA%\FloeAgent\Data`. Keep space for both copies and leave both drives connected. External attachments and selected projects stay where they are.

Each task has a directory under `Tasks`. Common package caches and temporary files for native child commands default to `Cache`. Project dependencies, WSL and tools with explicit paths use their own configuration. Independent conversations retain their file access restrictions.

Under Model providers, fetch, filter and select multiple models, then save once. The first selection is used for testing and optional default selection. Online results and presets have separate labels. Enter an ID manually if a listing is unavailable. Edit, hide, disable or remove each saved profile independently. Hidden models can still review actions. Disabled models cannot.

Choose a context window and maximum output preset or enter exact token counts. A blank context uses the catalog size when known or 128000 otherwise. Blank output uses the provider default. Agent and Plan share model reasoning effort. Chat has a per-conversation choice. Omit reasoning parameters suppresses reasoning fields.

Approvals sets the default for new tasks. Override it in a local project task. Ask confirms project changes individually. Auto approval exempts eligible low-risk reversible text changes outside repositories. Eligible repository edits go to the selected reviewer, which may receive your instruction, relative path and proposed change. Missing or uncertain reviews and high-risk changes require your decision. Full access requires a second confirmation and supports an optional app password. It permits direct local project changes. Local commands can affect files outside the project and system settings with Floe’s current permissions. Known destructive commands are blocked. Auto approval can send commands and relative paths to the chosen reviewer. Web and remote writes still require confirmation. Review and revoke device project grants here.

Use Ctrl+F in a conversation, F3 or Shift+F3 for matches, Ctrl+Shift+A for attachments and Ctrl+Shift+E to expand the composer. Open file changes from completed tasks and recent projects and files from Space.

## Device Link v2 (Beta)

通过左下角齿轮进入「设置 → 设备 Beta」，可分别开启中心、任务执行和密文转发，设置主备中心。先在两端配对并核对设备标识，再在执行电脑为对方授权指定项目。兼容的移动端可以交办任务、查看进度、回答提问、审批、追加指令、停止和取回结果。读取项目文件需另行开启，写入需逐次批准。更改授权范围或在本机接手后，旧授权无法再读取后续任务内容。

跨网连接默认关闭。开启后优先直连，默认尝试第三方公共 Iroh 中继，也可填写兼容的 HTTPS 中继。第三方可见连接元数据，可能限流或不可用。Floe 不提供联网账号、信令、中继或任务存储服务。详见[当前验收记录](Qualification/DEVICE_NETWORK_V2.zh-CN.md)。

## Device Link v2 (Beta)

Open the gear at the bottom left and choose Settings → Devices Beta. Select directory, execution and encrypted forwarding roles independently, then choose primary and backup directories. Pair and verify the IDs on both sides. On the executing computer, grant a specific project to the peer. Compatible mobile clients can start, follow, answer, approve, steer and stop tasks and retrieve results. File access requires a separate grant and each write needs review. A local follow-up stays private to the desktop unless global remote control was separately granted.

Cross-network mode is opt-in. It prefers direct paths and can use third-party public Iroh relays or a compatible HTTPS relay of your choice. Relays see connection metadata, may rate limit traffic and have no availability guarantee. Floe hosts no accounts, signaling, relays or tasks.

## WebUI

左下角齿轮 → 通用 → WebUI → 打开网页。默认关闭，每次开启只提供独立对话。可在桌面勾选已登记的项目，另开「文件」后，网页任务能按相对路径读取项目文本，写入逐次在桌面确认。网页只能查看和停止本次开启后在授权范围内新建的网页任务。提问在桌面回答，网页不能审批或运行命令。同名共享项目用编号区分。

取消项目或更改文件许可会停止该范围的运行并移除网页访问。关闭 WebUI 会断开本机浏览器，已接单的任务留在桌面继续。刷新网页后可从桌面重新打开。

Open the bottom-left gear → General → WebUI → Open in Browser. WebUI starts off. Each activation starts with independent chat only. Select registered projects on the desktop. Enable Files separately to let new tasks read project text by relative path. Confirm each write and answer questions on the desktop. The browser can view and stop only new WebUI tasks in the current scope. It cannot approve actions or run commands. Shared projects with matching names are numbered.

Removing a project or changing Files stops its active web task and removes browser access to its previous tasks. Turning WebUI off disconnects the local browser and leaves accepted tasks running on the desktop. Reopen from the desktop after reloading.

[本地验证记录](Qualification/WEBUI.zh-CN.md)

## 安装与升级

1. 在 [Windows 正式版](https://github.com/JiangNanGenius/floe-agent/releases/tag/floe-windows-v1.0.8) 下载 `Floe-Agent-Setup-1.0.8-x64.exe` 和同名的 `.sha256`。用 PowerShell 的 `Get-FileHash` 核对 SHA-256。安装包暂无 Authenticode 签名，Windows 可能提示未知发布者。请确认下载来源和摘要再安装。手动升级前从系统托盘退出 Floe Agent，无需卸载旧版。
2. 在设置中添加模型，选择 OpenAI Chat Completions、OpenAI Responses 或 Anthropic Messages，填写服务地址、模型 ID 和服务要求的密钥。密钥由当前用户的 Windows DPAPI 保护。按模型实际能力开启图片输入、工具调用。「获取模型」只查列表。若列表不可用，可手动输入模型 ID，再选择「测试模型调用」发送一条可能计费的短消息。测试不发送聊天记录，也不调用工具。
3. 新建会话，可选择已有的本机项目文件夹。聊天可读取文本和访问公开网页。计划支持调查、制定清单和提交计划。执行模式可编辑项目文件、运行命令和调用已配置的扩展。原生命令以你的账户运行，可能影响项目以外的文件。批准前请核对命令和工作目录。WSL 需要已安装的可用发行版。
4. 设备连接默认关闭。分别在两端导入对方的配对文本，然后在 Windows 端单独允许远程控制。仅向可信设备授权。授权后可查看现有任务、审批、回答、补充指令和停止。从手机发起新任务还需要电脑端单独授权项目。撤销授权可保留配对，也可移除设备。
5. 应用在前台空闲时自动检查更新，两次成功检查至少间隔 24 小时，也可手动检查。更新需要确认。更新使用独立的 Ed25519 签名和安装内容摘要。关闭窗口可保留托盘进程，卸载前请从托盘退出。

会话、工具记录和设置默认保存在 `%LOCALAPPDATA%\FloeAgent\Data`，卸载时保留。项目文件留在原路径。消息、附件以及工具返回的内容可能发送至配置的模型或扩展服务，请先确认分享范围。

## Installation and upgrades

1. Download `Floe-Agent-Setup-1.0.8-x64.exe` and its `.sha256` file from the [Windows release](https://github.com/JiangNanGenius/floe-agent/releases/tag/floe-windows-v1.0.8). Check the SHA-256 with PowerShell's `Get-FileHash`. The installer has no Authenticode signature. Windows may display an unknown publisher warning. Verify the source and digest before installing. Before upgrading, quit Floe Agent from the system tray. Leave the previous installation in place.
2. In Settings, add a provider URL, model ID and an API key if required. Choose OpenAI Chat Completions, OpenAI Responses or Anthropic Messages. Windows DPAPI protects keys for your account. Enable images and tools according to the selected model. Fetch models only requests a list. If the list is unavailable, enter a model ID manually and choose Test model call to send a short message. The provider may charge for this test. It sends no chat history and uses no tools.
3. Choose a local project folder when needed. Chat reads text and public web pages. Plan supports investigation and checklists. Agent can change files, run commands and call configured extensions. Review the command and working directory before approving. Native commands run as your user and may affect files outside the project. WSL requires a working distribution.
4. Device Link is off by default. Exchange pairing text on both devices and separately enable remote control in Windows for a trusted peer. A peer can view, approve, answer, steer and stop existing tasks. Starting a task from a phone also requires a separate project grant on the PC. Revoke control or remove a peer at any time.
5. The app checks for updates when visible and idle, at least 24 hours after the previous successful check. Manual checks are also available. Confirm installation when prompted. The update feed uses a dedicated Ed25519 key and payload digests. Quit from the tray before uninstalling.

Uninstall preserves conversations, tool records and preferences. The default work folder is `%LOCALAPPDATA%\FloeAgent\Data`. Project files stay in place. Messages, attachments and tool results may reach the configured provider or extension services.

## Engineering

The [Windows workflow](../.github/workflows/windows-preview.yml) is the build entry point. Use a clean x64 Windows runner with .NET 10, Swift 6.4.4, MSVC, Rust, Python, PowerShell 7 and NSIS. Keep Git line endings unchanged. The Avalonia workbench owns local SQLite history and approval UI. It sends one conversation to a Swift child process over UTF-8 JSON lines. Native file, command, extension and Device Link access stays in the desktop host.

- [Host permissions and tools](Host/README.md)
- [Device Link transport](Link/README.md)
- [Update implementation](Updates/README.md)

For a producer build, run the workflow on the exact release commit. Keep the Windows tag under `floe-windows-v*` and use a regular GitHub release for a stable version with Latest disabled (make_latest=false). Before signing, run `Packaging/prepare_feed.py` against the successful run and matching immutable tag. The macOS release owner runs `Packaging/keychain.py sign` locally. CI only receives the public key. Check published assets with `Packaging/verify_release.py --feed` before any separately authorized activation of `feed/preview.json` on main, then repeat against the live feed. Never move a published tag.
