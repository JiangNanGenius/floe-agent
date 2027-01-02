# 设备与项目任务 · Devices and project tasks

Linux 桌面包在原有 CLI 之外提供 `floe-linux device`。三个角色默认关闭，只有 `serve` 监听。设备身份和项目记录由当前系统用户持有。Floe 不提供联网账号、信令、中继或任务存储服务。任务始终在选中的执行机上。普通 `chat` 不调用这些工具。

普通任务会在有进展时继续执行，工具调用和结果翻页没有累计次数限制。反复执行相同操作、或在两种操作之间来回切换却没有新结果时，Floe 会提示模型调整做法，持续空转时停止调用并请求总结。审批、临时聊天和专项任务仍按原有规则处理。

Regular tasks can keep making progress without a fixed total number of tool calls or result pages. If the model repeats an action or alternates between two actions without new results, Floe prompts it to change approach. Continued repetition ends tool use and prompts a summary. Approvals, Temporary Chat and special task budgets still apply.

## 构建

在匹配目标系统 glibc 的 Linux 上使用 Swift 6.2、Rust、Python 3.11+ 和 patchelf。执行机需要共享核心。Shell 还需要可用的 bubblewrap 和用户命名空间。以下路径均使用绝对路径，STAGE 为尚不存在的目录，OUT 为打包输出目录。

```bash
cd FloeLinux
FLOE_BUILD_JOBS=2 bash Scripts/build-device.sh "$STAGE"
FLOE_DEVICE_BIN="$STAGE/bin" FLOE_BUILD_JOBS=2 bash Scripts/package-linux.sh --release-names "$OUT"
```

构建脚本按 Windows 共享核心的源码清单校验后，在临时树里应用 Linux 的 App Group、传输及编译适配，使用 Linux 原有的 swift-asn1 固定版本。设备传输复用 FloeWindows/Link/native/floe-link-native 的 Cargo.lock 和 C ABI v1。保留完整目录。省略 FLOE_DEVICE_BIN 时仍生成仅本地 CLI 的包。不同架构或不同 glibc 基线的产物应分目录存放。

从桌面包解压出的目录名为 `floe-linux-desktop-<版本>-<架构>`。下面的用户服务示例使用固定安装路径。升级前先等待任务结束、关闭桌面并停止服务，备份状态目录，另存旧安装目录。不要混用不同版本的文件。需要回退时，先停止新服务、保留新数据，再恢复旧程序和对应备份。

The Desktop archive extracts to `floe-linux-desktop-<version>-<arch>`. The user service below expects a fixed installation path. Before upgrading, let tasks finish, close the desktop app, stop the service and back up the state directory. Keep the previous installation separate. To roll back, stop the new service, preserve recent data and restore the old installation and its matching backup.

### 已有安装 / Existing installations

1. 请先确认原服务的用户、启动方式、程序路径和实际状态目录，核对未完成任务、待批事项及计划。暂停外部定时调用，确认没有即将执行的计划。保留原有授权，勿重新初始化、配对或授予权限。
2. 经确认后，关闭所有使用该目录的界面，按原方式停止唯一服务。确认已退出且不会自动重启。离线备份完整私有状态目录、启动项和配置。已有设备的 `identity` 与 `devices.sqlite3` 必须成对存在。缺失、失权、版本不明或路径变化时请停止。切勿上传备份或复制给另一台运行中的设备。
3. 将核验过的新包整体换到原安装路径，保留旧目录。只按原方式恢复先前运行的服务。核对设备身份、配对、项目、权限、模型、草稿、历史和计划。地址变化、连接异常或回执不明时先查状态，不要重发或扩大授权。
4. 回退前停止新服务并单独保存新状态。确认没有未核实的执行、授权变动或新数据后，才可恢复配套旧目录和离线备份。否则先人工核对，避免重放计划、丢失记录或重新授予已撤销的权限。

Confirm the original account, launch method, paths, pending work and schedules. Pause external triggers. Close all clients, stop the one service and check that it stays stopped. Back up the entire private state, launcher and configuration offline. A paired device needs both its original identity and database. Stop if either is missing or the owner, paths or version cannot be verified. Keep backups private. Do not initialize, re-pair or broaden grants.

Switch the complete verified directory into the original location and keep the previous installation. Restart only the previously active service through its original launcher. Check identity, pairings, projects, permissions, models, drafts, history and schedules. Investigate an uncertain receipt before resending anything. For rollback, stop the new service and preserve its state separately. Restore the matching old program and state only after ruling out new work, changed permissions and uncertain operations. Otherwise reconcile them first.

## 首次配置服务 / First-time service setup

用普通用户将解压目录放在 `~/.local/opt/floe-linux`。设备状态目录与普通命令行任务分开，必须是本人拥有的 0700 真实目录。不要让它包含项目或位于项目内。

```bash
mkdir -p "$HOME/.local/state" "$HOME/.config/systemd/user"
cd "$HOME/.local/opt/floe-linux"
device() { ./floe-linux device --state-root "$HOME/.local/state/floe-linux" "$@"; }
device init
device configure --name "Build PC" --center on --forwarder off --executor off
device diagnose
install -m 644 floe-linux.service "$HOME/.config/systemd/user/"
systemctl --user daemon-reload
systemctl --user enable --now floe-linux.service
device status
```

用 `systemctl --user disable --now floe-linux.service` 关闭。前台可用 `device serve`，指定 `--loopback` 时仅绑定本地回环，必须关闭中继。避免在正在执行任务时更改角色、模型、主备和中继。服务会重新载入，未完成的运行可能中断。

执行角色使用本机选择的模型。基础地址示例需要替换为自身服务，支持 chat、responses、anthropic。使用 HTTPS 或回环 HTTP。默认 systemd 示例适合无需密钥的本机模型。需要密钥时，先停掉用户服务，在前台从本地凭据工具向 `device serve --key-stdin` 管道提供单行密钥，只在该服务进程存活期间使用。不要把密钥写入服务、参数、环境文件或历史。云端协议测试用随机值和回环提供方，每次销毁测试进程和临时目录。真实服务的一次性测试见 README。

```bash
device configure --executor on --provider chat --base-url http://127.0.0.1:8080 --model "$MODEL"
```

## 工作台与浏览器 · Desktop and WebUI

设备包包含 `Desktop/` 和仓库共用的 `FloeWebUI/public/` 四个静态资源。服务和 WebUI 不依赖 GTK。仅桌面需要 GTK 4、Python GObject 绑定、SVG 和图标支持。Ubuntu 可使用 `python3-gi gir1.2-gtk-4.0 librsvg2-common adwaita-icon-theme fonts-noto-cjk`。桌面与常驻服务通过当前用户私有的 Unix 套接字通信。关闭浏览器入口或桌面窗口均不会停止任务。

在同一目录和账号下，沿用上文的 `device` 函数。先初始化并启动服务。可以在桌面单独设置工作台模型，或从已开启执行角色的设备继承配置。下例的 ui-grant 会同时授权桌面和网页。仅供桌面使用时，从桌面添加项目。选择空的专用工作目录并保留 PROJECT 的 UUID 供撤权使用。

```bash
PROJECT=$(cat /proc/sys/kernel/random/uuid)
WORKSPACE="$HOME/floe-studio"
mkdir -m 700 "$WORKSPACE"
device ui-grant --project "$PROJECT" --workspace "$WORKSPACE" --name Studio
device list
./floe-linux desktop
```

桌面默认使用 `~/.local/state/floe-linux`，可加 `--state-root DIR`、`--language zh|en` 或 `--theme light|dark`。可选执行 `python3 Scripts/install-desktop.py` 为本人安装应用菜单入口。安装器不会替换已有启动项。左下齿轮或 Ctrl+, 打开设置，默认进入「通用」。在「设备」中可查看设备状态和添加仅桌面可用的文字项目。「通用」中的 WebUI 开关控制浏览器入口。开启时点「打开网页」，在「选项」取得一次性配对码。桌面关闭 WebUI 以后仍可独立使用。

### 任务权限 · Task permissions (after 1.1.6)

桌面添加新项目时可勾选文件访问，默认仅文字。请确认目录后再授权。网页共享需另行设置。 在「设置 → 设备」可修改已有项目的文件权限。撤销文件权限也会关闭网页共享和任务的完全访问。

在有文件权限的本机项目中，打开智能体任务的「权限 → 开启完全访问」，再次确认。新任务首次发送时才保存，草稿授权最长 30 分钟。后续对话沿用此任务的选择，可在同一位置关闭。移动到其他项目后需要重新授权。

完全访问只免去低风险操作的确认。可查看项目子目录内的名称。设备服务检测到可用的 bubblewrap 时，下一轮还可在只读项目副本中使用受限的 pwd、ls、cat 和 wc。新建或修改文件仍需逐次确认。无项目会话、聊天、计划、目标、定时触发、网页和远程任务不获得此权限。

在「设置 → 通用 → 完全访问验证」中可选择二次确认、二级密码或系统指纹。更改验证方式需先通过当前验证。指纹需要可用的 fprintd 和当前系统用户已录入的指纹。此设置只保护 Floe 的开启操作，不能替代操作系统账户保护。

New desktop projects are text-only unless you choose file access. Check the folder before granting access. Configure browser sharing separately. Change existing grants under Settings → Devices. Revoking file access also clears web sharing and Full Access for that project.

For a local Agent task in a file-enabled project, open **Permissions → Enable Full Access** and confirm. A draft approval expires after 30 minutes and is saved to the task on first send. Follow-ups retain the choice. Turn it off in the same menu. Moving the task to another project clears the choice.

Only low-risk operations skip prompts. The agent can list names in project subfolders. If the service detects working bubblewrap isolation, the next turn can also use restricted pwd, ls, cat and wc commands on a read-only project copy. File creation and editing still require individual approval. Personal conversations, Chat, Plan, Goal, scheduled runs, browser and remote tasks do not inherit this permission.

Choose confirmation, a secondary password or system fingerprint in **Settings → General → Full Access verification**. Changing methods requires the current verification. Fingerprint verification requires fprintd and an enrolled finger for the current system user. This setting protects the Floe prompt. Keep your operating system account secure.

### 模型供应商 · Model providers

点「供应商目录」可按供应商、别名或模型 ID 离线搜索。选中对话模型只会填入表单，仍可手动修改或取消。仅供检索的条目和非对话候选无法填入。目录不代表账户权限。

首次使用可点「配置模型」，也可以在「设置 → 模型供应商」核对接口类型、服务地址和模型 ID。支持 OpenAI Chat Completions、OpenAI Responses 和 Anthropic Messages。使用 HTTPS，或仅对 127.0.0.1 和 ::1 使用 HTTP。地址中不要放凭据、查询参数或片段。保存只检查配置格式，下一次实际任务才连接模型。

- 默认沿用设备执行配置。保存工作台模型后，桌面可直接使用它，已配对浏览器只能在已有授权项目中使用它。不会打开远程执行、远控、WebUI 或授予新项目。普通 CLI 对话和其他设备的任务仍使用原配置。选「恢复设备配置」可撤销覆盖。若设备执行角色关闭，恢复后工作台暂停执行，原记录保留。
- 密钥默认只在当前服务中保留。勾选「存入系统密钥环」需安装 libsecret-tools 并解锁 Secret Service。重启时若无法读取，需重新提供密钥。同一接口和地址可留空沿用当前工作台密钥，切换服务时请重新输入。设备密钥不会复制到工作台。
- 排队、运行、待回答、待审批或停止期间不能换模型。改变接口、地址或模型后，旧结果仍可查看，不能向新模型续发原任务或上下文。旧记录没有来源信息时，在切换后须新建任务。新的请求可能包含选中的附件和授权工具返回的数据，请先核对目标服务和项目。

Search **Provider catalog** offline by provider, alias or model ID. Selecting a chat model fills the editable form. You can still cancel. Search-only entries and non-chat models cannot fill the form. The catalog does not verify account access.

In **Settings → Model providers**, choose an API type, endpoint and model ID. Use HTTPS or loopback HTTP. A key stays in service memory by default. **Save in system keyring** needs libsecret-tools and an unlocked Secret Service. The same protocol and endpoint can reuse the current workbench key. Enter a new key when changing services. Do not put credentials in URLs, drafts or commands.

A workbench override applies to the desktop and, within authorized projects, paired browsers. It does not enable remote execution or WebUI. **Use device settings** restores the existing executor configuration. Finish or stop active tasks before switching. Old results remain available within their grants, but a different provider cannot continue the old task.

点击「获取模型」读取账户列表，在「选择模型」中勾选要保留的模型，点名称设置默认值，也可直接填写 ID。获取失败保留原选择。「测试模型」会发送一条简短的测试消息，可能产生费用。保存本身不调用模型。可指定已选模型辅助审核 Markdown、纯文本、CSV 和 reStructuredText 写入，设置是否思考。在已有项目任务的「权限」中可单独指定。审核会把用户指令和拟写入内容发给审批模型，超时或无结论时由你判断，写入仍需本人确认。

Use **Fetch models** to query the account. In **Select**, tick models to retain and click a name to choose the default. Manual IDs remain available. Failed refreshes preserve selections. **Test model** sends a short message that may incur charges. Saving alone makes no model call. Optionally pick a saved reviewer ID and reasoning preference for Markdown, text, CSV and reStructuredText writes. Override this under Permissions in an existing project task. Review sends the instruction and proposed content to that model. You confirm writes even if the reviewer approves or times out.

### 技能 · Skill Hub

「设置 → 技能」提供项目盘点、文档审校和发布核对。选择一项查看全文，点导入后再启用。「刷新目录」验证官方签名，保留上次通过验证的目录，按平台显示预览。当前官方在线目录只标注 iOS，不能在 Linux 上安装这些包。

**Settings → Skills** includes Project inventory, Document review and Release checklist. Preview, import and enable a copy. **Refresh Hub** verifies the official signature and retains the last verified catalog. The current online catalog lists iOS packages for preview only.

在带设备服务的桌面打开「设置 → 技能」，选择本机的 `SKILL.md`，核对预览，再导入。仅保存本机文字副本，导入和替换后均为停用。启用后，新启动的本机项目或独立目录的智能体首轮可通过 `skill.read` 按需把技能正文发给当前模型。请勿导入含凭据或私人资料的文件。技能不会增加文件、命令或联网权限。停用或移除影响后续任务，已经开始的任务保留启动时的文字快照。移除不会删除原文件。聊天、计划、临时会话、网页和远端不能读取技能。当前没有可安装的在线 Linux 技能包。

In the desktop app with the device service, open **Settings → Skills**, choose a local `SKILL.md`, review it and import a text copy. Imports and replacements start disabled. After you enable a skill, new local Agent tasks in projects or private folders can send its text to the selected model on demand via `skill.read` in their first turn. Keep credentials and private data out of skills. Skills cannot grant file, command or network permissions. Disabling or removing a skill affects future tasks. Active tasks keep their original snapshot. Removing a skill leaves the original file intact. Chat, Plan, temporary sessions, WebUI and remote devices cannot read skills. There are no installable online Linux offers in this build.

UTF-8，最大 32 KiB。仅接受以下两项单行元数据和纯文字正文，不执行脚本。最多保存 32 份，同时启用 12 份。
UTF-8, up to 32 KiB. Use exactly these two single-line metadata fields and a text body. Scripts are never executed. Store up to 32 skills and enable up to 12.

```markdown
---
name: desk-reading
description: Summarize the supplied text.
---
Write a one-paragraph summary in the original language.
```

### 桌面操作 · Desktop controls

新任务右上角的「任务检查器」可以打开文件和只读浏览器。未选项目时，点「文件」再选已允许文件访问的项目。取消保留原稿，选择项目会沿用首页文字和该项目自己的附件。浏览器仅阅读公开 HTTPS 网页的静态文字，选文可连同来源追加到草稿。返回不会发送或创建任务。

In a new task, use **Task Inspector** at the top right for files and the read-only browser. Without a selected project, **Files** lets you choose a project that already has file access. Cancel to keep your draft. Selecting a project keeps the home text and loads only that project's attachments. The browser reads static text on public HTTPS pages. You can append a selection and its source to the draft. Returning does not create or send a task.

- 侧栏「任务中心」按授权列出工作台会话，优先显示待处理、需核对和执行中的任务。点条目打开原会话，在对应轮次回答、审批、停止或查看结果。中断或有未发送内容时，请先核对记录和项目文件。此处不展示其他设备的控制任务或普通 CLI 历史。
- 全局「新建任务」默认显示「无项目」。配置模型后可以直接发送。普通会话保存在本机侧栏「会话」中，可搜索、续聊、归档和恢复。无项目的新智能体任务使用工作与数据目录下的 PrivateTasks，每个会话单独保存。点「权限 → 打开任务文件」查看。写入需审批，不能执行命令。删除会话保留文件，迁移数据目录会一起迁移。旧的纯文字会话保持原权限。
- 新任务中可点输入区「无项目」或当前项目名切换项目。撤权后原会话不可用，须手动切换会话或新建任务。各项目的新任务与首页共用一份文字和选区，附件只在原授权项目下显示。切换项目不发送，发送前请核对项目目录和附件，尤其是同名项目。箭头仅展开或收起历史。
- 回车和 Shift+回车换行，Ctrl+回车或发送按钮提交。展开编辑器共享原文，完成或 Esc 返回。已有会话的各轮草稿独立保存在本机，不同步到浏览器。撤销或更换授权会移除该项目的附件选择、旧项目草稿和会话草稿。首页普通文字仍保留。请勿输入凭据。
- 在普通新任务中已有文字或附件时，点「新建任务」或按 Ctrl+N 把当前稿件收在原项目或个人名下，再进入无项目新任务。点侧栏项目名或行内加号，也会把当前稿件收在原处，再进入指定项目的新任务。只有用输入区切换项目才沿用当前文字和选区，附件保留在原授权项目中。单纯返回首页、重开和发送不会收起稿件。
- 在原项目或无项目的新任务顶栏，点「恢复未发送草稿」（Recover Unsent Draft），按本地时间从新到旧选择。只在有稿可取时显示。恢复会取回文字、选区、模式和原附件引用，当前有稿则互换，不自动发送。附件变动或其他窗口修改了草稿时不会覆盖。撤销或更换项目授权后不能再取回原授权下的稿件。
- 升级前的项目草稿留在原授权下。处理完首页文字和当前附件后，点「恢复旧项目草稿」才会把它导入首页并在原项目恢复附件选择。不会自动提交。发送时再次核对当前版本、项目和文件。
- 运行中默认排队发送下一轮，点「排队」可切换成「引导」。方块只停止当前运行。在待发消息的「消息操作」菜单中可编辑、移除、上移、下移、移到队首或转为当前运行的指引。移到队首保留其余消息的相对顺序，不打断当前运行。尚未交给模型进程的指引可以移回队列。本机会话中还可编辑或移除待传递指引。输入框空白时，选择「撤回到输入框」可把一条待发消息或指引放回该轮草稿，不会自动发送。已接收指引不保证最终被模型采用。等回答或审批时，指引不会代替人工决定。
- 每轮成功后才会在同一项目、同一会话中派发下一轮。取消、失败、服务重启时不自动重发待发消息。每轮保留单独的任务 ID、运行 ID 和原操作回执。桌面上从同一条会话打开，点「上一轮」查看原结果，末轮成功后可以直接追问。网页和 CLI 仍按各轮任务查询。后续模型输入包含最近 8 个已完成轮次的用户文本和回复，每轮分别最多 2048 和 4096 个字符。不会重放文件操作或继承审批。
- 获得 `--files` 权限的项目可在新任务中点回形针，选择项目里的 UTF-8 文本。列表最多显示当前目录前 1024 项中的 128 个候选，也可以输入项目内相对路径。点附件的叉号移除。最多 4 份，每份 32 KiB，合计 64 KiB。草稿只保存项目相对路径和版本信息。发送和实际读取时会检查权限、文件身份与内容摘要。文件变动后需重新选取。附件正文会发送给配置的模型，模型回复可能引用原文。请勿附上敏感内容。
- 提问和文件审批分别处理。单选和多选题按题目提供备注，选择后须提交。审批前请核对项目目录、文件和全部变更，授权仅限本次操作。无屏时使用 `ui-answer` 从标准输入提交普通文字或选项的完整 title。多选或带备注的题可提交 `{"selected":["A","B"],"note":"两项都要"}`，其中值应替换成题目提供的选项文字。

Task center opens the original workbench conversation for pending requests, review, stop and results. With a configured model, send directly from **No project**. Conversations persist in local history. You can search, continue, archive and restore them. New Agent conversations without a project each have a folder under PrivateTasks. Open it under Permissions. Writes need approval and commands are off. Files survive conversation deletion and move with the data folder. Existing text conversations keep their prior permissions. To work in a project, click **No project** and choose one. After revocation, explicitly switch conversations or start a new task. Use the arrow beside a project to expand its history. Attachments stay with their original project grant. Conversation drafts stay separate. Switching or restoring never sends a message. Enter adds a line. Ctrl+Enter sends, queues another turn by default during a run, or guides the active run when selected. Stop is separate. Open Message actions on a queued message to edit, remove, move up or down, move to front or guide the current run. You can move pending guidance back to the queue. In local conversations you can also edit or remove pending guidance before delivery. When the input is empty, Return to input moves a queued message or pending guidance to the draft for that turn without sending it. Moving to the front keeps the other messages in order and does not interrupt the current run. Queued turns only advance after success. Follow-ups use up to eight preceding turns from this conversation. Select answers and submit them separately from file approval. Desktop drafts stay in the private local database. New tasks with file access can include up to four UTF-8 project files (32 KiB each, 64 KiB total) sent to the configured model.

With unsent text or attachments in a new task, **New task** or Ctrl+N saves the draft in its original project or personal space and opens **No project**. Clicking a sidebar project name or its plus saves the current draft in its original scope and opens a new task in that project. Switch projects in the composer to keep the current text and selection. Each project's attachments stay separate.

In a new task in the original project or **No project**, **Recover Unsent Draft** appears in the top bar only when drafts are available. Choose by local time, newest first. This restores the text, selection, mode and attachment references. If you have another draft open, the two swap places. Changing or revoking the project grant prevents recovery. **Restore previous project draft** imports a pre-upgrade draft into an empty composer.

**网页只显示明确共享的项目和当前授权下从网页发起的任务。** 桌面历史、无项目会话、聊天、计划、目标和远程任务不会共享。桌面在「设置 → 通用 → WebUI → 共享项目」按项目开关，先开文字任务，需要时再开文件访问。同名的共享项目以网页上的编号对应，本机还显示目录后缀。旧授权没有来源记录的项目需重新选择。切换权限或撤回共享后，原授权下的网页任务不再显示。仅关闭 WebUI 会断开浏览器，保留项目授权，已接单的任务继续运行。

`device ui-grant` 同时授权工作台和网页，默认仅文字，`--files` 同时允许两边访问项目文件。以下命令只修改已有项目的网页权限，按需选择一条。files 要求桌面本身已有文件权限，写入仍需在本机逐次审批。网页不能自行授权、审批或运行命令。用 `device ui-revoke --project "$PROJECT"` 撤销整个工作台项目。只配对可信浏览器，撤权不能收回已取回的内容。

```bash
device web-project --project "$PROJECT" --access text
device web-project --project "$PROJECT" --access files
device web-project --project "$PROJECT" --access off
```

右键点消息或回答，或聚焦后按 Shift+F10 打开菜单。也可点消息旁的更多按钮。复制只取显示的文字。复用会把内容追加到当前草稿末尾，仍需手动发送。临时聊天只能追加到当前临时草稿。在查找结果中，工具栏的更多按钮作用于当前命中的消息。

Right-click a message or answer, press Shift+F10 while focused, or use its More button. Copy takes the displayed text. Reuse appends to the current draft without sending it. Temporary Chat keeps reused text in the current temporary draft. In search, the toolbar menu targets the current match.

### 公开网页 · Public web

联网默认关闭。在「设置 → 通用」开启公开网页并保存，允许本机任务和临时聊天读取公开 HTTPS 文字页面。填入支持 JSON 的公网 HTTPS SearXNG 搜索地址后可搜索。查询和网址会发送给外部服务。避免发送私人信息。此设置与 WebUI 的网页共享相互独立。

Public web is off by default. Enable it under **Settings → General** and save to let native tasks and Temporary Chat read public HTTPS text pages. To search, add a public HTTPS SearXNG search URL with JSON support. Queries and URLs go to external services. Keep private data out of requests. WebUI sharing has separate controls.

### 临时聊天 · Temporary Chat

在新建任务顶栏点气泡。仅在本机工作台有可用模型时启用。临时聊天使用单独的输入区，只处理文字，不使用项目、附件、文件、命令或设备工具。发送会把当前对话交给已配置的模型，服务商可能保留请求。每条输入最多 16 KiB，回复最多 128 KiB，最多 32 轮，对话编码后最多 512 KiB。

- 离开页面、新建任务、结束或退出窗口会取消请求，清除临时内容和未发草稿。折叠侧栏、打开设置和窗口失焦不会清空。停止或断流后可以手动重试，不排队、不自动重发。
- 点「保留为会话」才会在本机保存完整问答和未发送草稿。发送中点保留会等待本轮成功。保留后以无项目「聊天」继续，原首页草稿不变。保留失败时仍可在当前页查看。临时聊天不向已配对浏览器或其他设备开放。

Use the speech bubble in the New Task header with a configured model. Temporary Chat uses a separate text editor with no project, attachments, files, commands or device tools. Sending shares the conversation with the configured provider, whose retention policy applies. Limits are 16 KiB per input, 128 KiB per reply, 32 turns and 512 KiB of encoded conversation.

Leaving the page, starting a new task, ending the chat or closing the window cancels the request and discards the session, including unsent text. Opening Settings, collapsing the sidebar and losing focus preserve it. There is no queue or automatic retry. **Keep as Saved Chat** waits for an active reply to finish successfully and saves completed exchanges and any pending draft together. Continue locally in Chat without a project. The home draft stays separate. Failed saves leave the temporary page intact. Paired browsers and remote devices have no access.

### 无屏访问 · Headless access

仅 `device serve` 和同一入口的用户服务会启动监听。`--help`、`task list`、`chat`、`web status` 不会代为启动服务。自动模式在启动或恢复自动时检查图形环境、显示套接字和登录会话。无 logind 时结合显示管理器、会话文件和进程等线索识别纯终端服务器。确认无屏才自动开，有图形或无法确定时保持关闭。可用下列命令持久覆盖，离线时也能保存选择。

```bash
device web status
device web on
device web pair
device web off
device web auto
```

以上为各自独立的操作。开启后查看 status 的 port，在本机浏览器直接访问 `http://127.0.0.1:端口/`。确保回环地址不走代理。远程使用时，在自己的电脑把 PORT 设为执行机报告的端口，SSH_HOST 设为自己的 SSH 目标，再建立隧道。两端必须使用相同端口以匹配 Host 和 Origin。

```bash
ssh -N -o ExitOnForwardFailure=yes -L "127.0.0.1:${PORT}:127.0.0.1:${PORT}" "$SSH_HOST"
```

在执行机可信交互终端执行 `device web pair`，将 ticket 输入网页。配对码仅可使用一次，90 秒失效，再次签发会替换未用配对码。不要录屏、重定向或写进脚本。网页会话最长 30 分钟，刷新后可重新配对。关闭入口或重启服务会使所有旧会话失效，重新开启后请重新查询端口。WebUI 只监听 IPv4 回环随机端口，不要公开映射。

网页显示等待时，可在桌面打开任务，或在本机从 `device tasks` 找到对应的 id 和 run。执行 `device inspect --task "$TASK" --run "$RUN"`，核对 detail 中的 pendingQuestion 或 pendingApproval。回答使用 requestID，审批使用 callID。每个新操作生成独立 UUID，重试原操作保留原 UUID。以下两项按实际待办分别执行，审批示例选择拒绝。只有核对完整变更并愿意执行时才可改为 allow。

```bash
ANSWER_ID=$(cat /proc/sys/kernel/random/uuid)
printf '%s' "$ANSWER" | device ui-answer --task "$TASK" --run "$RUN" --request "$REQUEST" --id "$ANSWER_ID"
REVIEW_ID=$(cat /proc/sys/kernel/random/uuid)
device ui-review --task "$TASK" --run "$RUN" --call "$CALL" --decision deny --id "$REVIEW_ID"
```

Start the device service and configure a workbench model or inherit an enabled device executor. Use `device ui-grant` to share only dedicated projects. Run `./floe-linux desktop` for the independent GTK window. The gear opens **General → WebUI**. Headless servers start WebUI automatically when safely detected. Explicit `web on` or `web off` survives restarts. Check `device web status`, use the same port over SSH and enter a short-lived code from `device web pair`. Under **WebUI → Shared projects**, share specific projects with paired browsers. Only web tasks created under the current permission are visible there. Desktop history stays private. Shared projects with matching names use the same numbers in the browser and on the desktop. Folder suffixes stay local. Select older projects again if their sharing history is unknown. Changing or revoking access hides previous web tasks. Turning WebUI off retains project permissions.

Adding a project in the desktop app keeps it local. The CLI command `device ui-grant` grants text access to both desktop and web, with optional `--files` for both. For an existing project use `device web-project --project "$PROJECT" --access text` to share text tasks, `files` to allow file access within desktop permissions, or `off` to stop sharing. Each write requires local approval. Answer questions and review writes in the desktop app or local terminal. Closing WebUI revokes sessions and leaves tasks running.

## 配对、中心和授权

**设备互联 / Device Link · Beta**

1. 两端分别执行 `device ticket`，经可信渠道交换配对码，并独立核对 `device status` 所示的完整 64 位小写十六进制公钥。配对码包含地址提示，不要公开。对端票据的一行原文通过标准输入交给 `device pair --peer "$PEER"`。重新配对清除旧授权。用 `device list` 检查权限，`device unpair --peer "$PEER"` 解除配对。
2. 中心开启 `--center on`，为允许登记和发现的设备执行 `device allow --peer "$PEER" --directory on`。成员使用 `device configure --primary "$PRIMARY" --backup "$BACKUP"`，两个 ID 必须已配对且不同。用 `device members` 查看发现结果。20 秒续期，60 秒过期。发现只提供地址，发起任务前仍要核对真实身份。主备可单独指定 off。
3. 跨网必须显式开启。用 `device configure --relay public` 尝试第三方 Iroh 公共中继，用 `--relay "$HTTPS_RELAY"` 指定自有兼容中继，用 `--relay off` 关闭。第三方可能看到地址与连接元数据，有流量限制且不保证可用。优先复用健康连接。中继不可用时仍可使用直连。
4. 使用授权主备转发时，转发节点开启 `--forwarder on`，本机对两个成员分别用 `device allow --peer "$PEER" --forward on`。两端也各自批准所选转发节点和目标对端的 forward。转发只搬运内层 Iroh 数据报，不解密任务。每目标最多 128 报，保留至多 3 秒。它与中心目录、项目控制、文件和旧版远控独立。
5. 在执行机为明确的设备授权一个真实项目。PROJECT 是本机选定的稳定 UUID。省略 `--files` 时只允许项目任务和文本结果，不开放项目文件工具。添加 `--files` 允许模型读取项目及对端读文件，新建和修改都要逐次确认。新建不覆盖已有文件，修改仅限下文所述的文本。另加 `--shell` 才能在逐次确认后在隔离的顶层普通文件副本里执行命令。无外网，修改随副本销毁，不继承主机密钥。若系统禁止创建隔离命名空间，即使已安装 bubblewrap，diagnose 也会显示 shell=false，模型不会获得 Shell 工具。请只授权不含敏感信息的专用项目，文件名过滤无法识别所有秘密。

```bash
device grant --peer "$PEER" --project "$PROJECT" --workspace "$WORKSPACE" --name "Demo" --files
device tasks
device revoke --peer "$PEER" --project "$PROJECT"
```

旧版全局远控开关为 `device allow --peer "$PEER" --remote on`，默认 off。仅投影该对端仍有权访问的任务。它不授予项目创建或文件权限。撤权或变更范围会使旧 grantID 失效，已取回到本机的独立文件由接收方管理。项目任务、审批和回执仅在原机私有 SQLite 中维护。

## 从另一端操作

**远程任务 / Remote tasks · Beta**

```bash
device projects --peer "$HOST"
scope=(--peer "$HOST" --project "$PROJECT" --grant "$GRANT")
op=$(cat /proc/sys/kernel/random/uuid)
printf '%s' '阅读项目中的说明并列出待办' | device create "${scope[@]}" --id "$op"
device receipt "${scope[@]}" --id "$op"
device progress "${scope[@]}" --task "$TASK"
device progress "${scope[@]}" --task "$TASK" --after "$CURSOR"
run=("${scope[@]}" --task "$TASK" --run "$RUN")
device result "${run[@]}" --output "$NEW_FILE"
```

从项目列表取得 projectID 和 grantID，从回执取得 conversationID 和 runID。每项变更都需新的操作 UUID。同一操作重试使用原 ID 和原参数。先查回执，pending 不重做，只有 unknown 才允许重发。进度是完整覆盖快照，保存 nextCursor 后按游标续读。终态由 lastTerminal 确认。结果分段读取，每段重验权限，完整摘要匹配才发布到新路径。加 `--path` 取项目内的相对文件。

`approve` / `deny` 加 `--call`，`answer` 加 `--request --question --revision`，`cancel-question` 加 `--request`。这些操作以及 `steer`、`stop` 均需上述 run 参数和各自的 `--id`。回答和追加说明从标准输入读取。例子中的 NEXT 是新 UUID。

```bash
printf '%s' '只处理本周变更' | device steer "${run[@]}" --id "$NEXT"
```

## 只读项目跟进 · Read-only project follow-ups

**跨设备跟进 / Cross-device follow-ups · Beta**

使用原来的执行角色和项目文件授权。发起端先用 `device projects --peer "$HOST"` 核对选中的电脑和项目，只有 `files=true` 且 `followVersion=1` 才能交办。无需打开全局远控或 Shell。执行机仍需满足上面的服务启动条件，跟进本身不调用模型。请只授权适合对端阅读的项目。

在发起端沿用上文的 `scope`。以下例子分别交办每天检查项目根目录的报价和只检查一次的简报。请按需选择，每个 `follow-start` 都会提交一份计划。

```bash
plan=$(cat /proc/sys/kernel/random/uuid)
device follow-start "${scope[@]}" --id "$plan" --folder . --kind quote --daily
device receipt "${scope[@]}" --id "$plan"
device follow-status "${scope[@]}" --plan "$plan"
device follow-status "${scope[@]}" --plan "$plan" --after "$CURSOR"

once=$(cat /proc/sys/kernel/random/uuid)
device follow-start "${scope[@]}" --id "$once" --folder notes --kind brief --once
device follow-status "${scope[@]}" --plan "$once"
```

保存操作 ID。断线先向原机查回执，只有 `unknown` 允许原 ID 原参数重试。`accepted` 表示已接单。用 `follow-status` 取得完整计划，更新本机记录后保存 `nextCursor`。仅 `checks` 中的 `draft` 表示有草稿，`empty` 为无材料，`unchanged` 为没有新增或修改，`failed` 为检查失败。每次控制都使用新的操作 ID 和最新 `revision`。可选 `pause`、`resume`、`stop`，停止后不能恢复。

```bash
change=$(cat /proc/sys/kernel/random/uuid)
device follow-control "${scope[@]}" --plan "$plan" --change pause --revision "$REV" --id "$change"
```

执行机本地可直接查看和停止。用 `follow-list` 返回的发起端 `peer`、`planID`、`revision` 操作。列表优先显示活动与暂停计划，最多 200 项。停止保留记录，撤销或重新授予项目权限会清除旧计划和草稿，旧授权不能再取回结果。

```bash
device follow-list
device follow-show --peer "$PEER" --plan "$PLAN"
device follow-stop --peer "$PEER" --plan "$PLAN" --revision "$REV"
```

- 首次和恢复时立即安排检查，此后每隔 24 小时检查。发起端可离线，执行机上的服务须保持运行。服务重新启动时只补一次过期检查。`--once` 只检查一轮，成功、无资料或失败都会停止。
- 只读指定目录直接子级的普通 UTF-8 文本文件（.md、.txt、.csv），跳过链接、隐藏项、常见凭据文件名及其他用户的文件。目录最多检查 4000 项，候选文件最多 500 份、单份 256 KiB、合计 4 MiB。超限会报检查失败。不会执行资料中的指令、修改项目或向外发送。
- 仅整理新增或内容变化的材料。报价可按「项目,数量,单价」表头核算明确的数字，如「支架,3,14」小计 42。缺价请核对原件。简报按文件摘录。保留最近 7 次检查，单份草稿最多 8192 个 UTF-8 字节，节选会标明。请人工核对后再使用。

Use a paired executor with file access and `followVersion=1`. Verify the computer, grant and folder before starting. An accepted receipt confirms scheduling. After disconnecting, check the original operation ID on the same computer before retrying. Read the latest revision before pausing, resuming or stopping. A stopped plan cannot resume. Use the local commands above on a headless executor. Revoking or replacing the grant clears its plans and drafts.

Daily checks run immediately and every 24 hours while the service is running, with one catch-up after downtime. A one-time check stops even if empty or unsuccessful. Only direct UTF-8 Markdown, text and CSV files are inspected. Drafts contain excerpts of new or changed files and explicit quantity × price calculations for quotes. Review them against the originals. No model calls, project writes or external delivery occur. The last seven checks are retained, with at most 8192 UTF-8 bytes per draft.

## 修改和恢复项目文本

`files.edit` 需要当前项目的 `--files`，不依赖 Shell。请先让模型读取文件。每次替换都要单独审批，检查相对路径、原文和新文，确认无误后再批准。工具只处理当前用户持有、有写权限的普通 UTF-8 文本，原文和新文分别不超过 32 KiB，实际还受工具参数 JSON 大小限制。链接、特殊权限位、Linux 扩展属性和不安全路径均拒绝。审批或提问等待上限为 240 秒。

批准将替换整份文件。iOS 441 的审批卡不显示原文，请在执行电脑上打开所示路径核对，并展开操作详情查看新文及前后 SHA-256 摘要。若显示不全或无法核实，选择拒绝。原文件可以是空文件，审批理由会明确标出。新文不得为空或仅含空白、不可见字符。超限时拒绝此次操作，不截断后送审。

提交前重新检查授权、目录、文件身份、权限、时间和原始字节。两次提案基于同一版本时，先提交的一次生效，另一项须重新读取再提案。新内容只发布到没有其他文件占用的名称。若发布途中遇到崩溃或名称被其他进程占用，请检查项目中对应的隐藏目录 `.floe-<审批 ID>/original` 和私有恢复记录，保留冲突文件，避免直接覆盖。

执行机在私有状态目录写入 `<审批 ID>.revision.json`，含原文、相对路径、运行 ID 与前后摘要。记录创建在发布前，仅凭它存在无法确认落盘成功。用下列本机命令查看已确认修改的 `edits[].approval` 并导出原文。

```bash
device inspect --task "$TASK" --run "$RUN"
device export-revision --approval "$APPROVAL"
```

导出会核验原文摘要，并在同一状态目录新建 `<审批 ID>.original.txt`，已存在时拒绝覆盖。两种文件权限均为 0600，仅本机用户可用。项目远端不能通过文件工具或结果接口读到状态目录。撤权会停止对端访问，本机恢复材料仍由执行机用户保管。恢复时先比较当前文件与记录中的修改后摘要，确认没有后续变更，再用本机编辑器手动合并。请勿分享状态目录。

## 常驻任务与恢复

同一服务最多同时执行两项任务。一个任务等待时另一个可继续，两项都在等待时，新任务排队，仍可查状态或取消。模型和工具循环最长一小时。用 `device tasks` 查本机任务的 id 和 run，分别填入 TASK 和 RUN。

```bash
device inspect --task "$TASK" --run "$RUN" --after "$CURSOR"
device cancel-local --task "$TASK" --run "$RUN" --id "$NEXT"
```

首次检查省略 `--after`，以后使用上次检查的 nextCursor。inspect 返回阶段、原因、工具记录和输出。仅当 resultAvailable 为 true 时有完整结果，失败或中断时输出可能只有一部分。取消沿用同一操作 ID 查询原回执，等待终态再确认已停止。服务重启后，未派发的队列可继续，已派发的任务标成 interrupted，使用原任务、运行 ID 和游标检查进度及本机文件。不会自动重放可能已经发生的操作。完整技能与历史同步尚未对齐。

### 在执行机核对项目变更

用 `device list` 查当前授权的 peer、project 和 grantID。以下 PEER 指获授权的对端。命令只读，每页最多十项任务，若 hasMore 为 true，下一页的 offset 增加 10。

```bash
device changes --peer "$PEER" --project "$PROJECT" --grant "$GRANT" --offset 0
```

逐项查看 changes 和 unknownEffects。只有当前文件的身份、时间、权限和摘要均与写入记录一致，而且原文备份与该路径、项目、运行和前后摘要相符，才会显示 `matches=true`。这是检查当时的状态。新建文件没有原文备份。旧记录即使摘要相同也可能缺少文件身份（noRecordedIdentity）。若文件已变、更换、缺失、含链接、备份校验失败或记录不完整，请保留现场，核实后再手动合并。命令不会删除新文件、写回原文或覆盖后续修改。此处只统计该授权下已记录的工具操作，不扫描整个项目的其他变更。

### 中断后由执行机用户确认续办

```bash
original=(--task "$TASK" --run "$RUN")
device resume-local "${original[@]}"
```

原运行仍在排队、执行、等待或停止时只显示当前进度。仅限未请求停止的 interrupted 任务续办。请先查看 review 中的原请求、部分输出、已完成步骤、文件状态、未处理输入数、未知副作用及模型地址。legacyIncompleteHistory 表示历史记录可能不全。不要根据部分结果推断操作成功。若决定继续，手动取本次 reviewDigest 作为 REVIEW，使用新的操作 UUID，输入这次要完成的具体指令。

```bash
op=$(cat /proc/sys/kernel/random/uuid)
printf '%s' '读取当前文件，说明哪些步骤已经完成、还缺什么' |
  device resume-local "${original[@]}" --confirm "$REVIEW" --id "$op"
device inspect --task "$NEW_TASK" --run "$NEW_RUN"
```

确认有效期为 240 秒。重新预览使上一份确认失效。确认和实际派发时会重新校验原授权、模型配置、任务和已记录的变更。回执中的 conversationID、runID 分别填入 NEW_TASK、NEW_RUN。确认回复丢失时，先对原运行再次执行不带确认的命令查回执。同一确认以同一 ID 和相同指令重试只返回原回执。每个中断运行最多续办一次。原任务和游标保留，新任务的 source 指向原运行。可用新任务和运行 ID 执行 `cancel-local`。

续办由本机服务执行，只允许生成答复及在原文件权限内列出、读取项目文件。配置的模型会收到新指令、有限的原请求和部分输出、工具状态与变更摘要，以及它读取的内容。旧审批、排队输入、写入和 Shell 均不重放。新指令、进度、回执和结果不向配对设备开放。原授权失效后，本机也不能通过这些任务命令再读取相关内容。iOS 441 和 Android b05 支持查看原运行进度，无法发起这项本机续办。

## 开发验证

`python3 -IB Scripts/test-follow.py -v` 验证公共跟进样本、权限、限额、版本与调度。用 `python3 -IB Scripts/test-follow-service.py "$BUNDLE"` 验证两个回环进程、回执防重、发起端离线、模拟过期后重启、单次简报、本机停止与撤权。

`python3 -IB Scripts/test-desktop-ops.py "$BUNDLE"` 用原生通道和合成模型核对附件版本与边界、问题、多轮上下文、队列和停机防重。

`python3 -IB Scripts/test-workbench.py "$BUNDLE"` 验证真实服务、回环 HTTP、桌面通道和 CLI 共享任务、拒绝越权、关停与重启。确认无屏的环境追加 `--headless` 验证首次自动开启。

`python3 -IB Scripts/test-continuation.py "$BUNDLE"` 使用两个真实进程和合成模型，覆盖中断、并发确认、版本检查、禁止写入和新旧任务隔离。

`python3 -IB Scripts/test-device.py -v` 跑公共向量与权限测试。指定 FLOE_TEST_ENGINE 为共享核心绝对路径可运行模型工具循环，指定 FLOE_TEST_SHELL=1 可测试隔离 Shell。用 `python3 -IB Scripts/test-flow.py "$BUNDLE"` 验证两个进程和合成提供方，在 Linux 上用 `python3 -IB Scripts/test-resident.py "$BUNDLE"` 验证并发审批、修改和恢复、慢连接、撤权、强杀及原机重启。用 `python3 -IB Scripts/test-link.py "$BUNDLE" --rounds 20` 验证四进程回环断线切换。主机和对端均绑定回环。公网链路和移动设备需另行验证。

### 本机工作区和会话 · Local projects and history

在「空间」的「文件」中选择允许文件访问的工作台项目，进入目录并预览 UTF-8 文本（最多 128 KiB）。目录扫描最多 1024 项，显示至多 128 项。新任务只能附上当前项目的合规文本，发送时会复核版本。切换浏览目录不会授权、切换任务或发送。工具箱在同一窗口的另一页。侧栏添加项目仍须主动授权，默认仅文字任务。

项目菜单可改显示名、浏览文件、查看项目任务。会话菜单可改名、置顶、归档或恢复。永久删除需确认，移除本机工作台整个会话和草稿，已配对网页也无法再读取；保留项目文件与防重回执。正在执行或有未决事项时不可删除。归档仅影响桌面整理，不是撤权。Ctrl+N 新建，Ctrl+F 优先查当前页面，Ctrl+Shift+F 跨项目查任务和正文，Ctrl+B 折叠侧栏，Ctrl+Alt+0 切换任务文件，Ctrl+. 停止当前任务，Ctrl+, 设置，Ctrl+Q 退出桌面。

In Space → Files, choose a workbench project with file access. Preview UTF-8 text up to 128 KiB. Each listing scans at most 1,024 entries and shows up to 128. Attach eligible text only to a new task in its own project. Sending rechecks the file version. Browsing never grants access or changes the selected task. Toolbox is the second tab. Adding a project still requires explicit authorization and grants text tasks only.

The project menu opens files and project tasks and changes the display name. Pin, rename, archive or restore from conversation menus. Confirmed permanent deletion removes a settled conversation and drafts from the workbench including browser access, keeping project files and replay protection. Archiving only organizes desktop history. Ctrl+N starts a draft, Ctrl+F searches the current view, Ctrl+Shift+F searches tasks and text across projects, Ctrl+B toggles the sidebar, Ctrl+Alt+0 toggles task files, Ctrl+. stops the current task, Ctrl+, opens Settings and Ctrl+Q closes the desktop.

### 主窗和创意模式 · Main window and Creative

新建任务、任务中心、空间和创意模式共用侧栏。任务中心可回到原会话。空间默认进入文件，顶栏切换文件与工具箱。空间和任务文件列表中的「新建文件夹」只在有权限的当前目录下创建一级，成功后进入新文件夹，不覆盖同名项。预览文本或 Office 文稿时可点「制作副本」，在原目录生成内容完全相同的新文件。重名时追加编号，不更改原件。会话右上角「任务检查器」可打开「进度」，按轮次查看状态、记录时间和活动汇总，无项目也可查看。检查器只展示当前轮和先前轮次，每页 8 轮。提问和审批仍在原会话处理。有确切写入记录时，「变更」列出本轮创建或编辑的文件。点文件只读查看与记录版本一致的当前文本，不提供历史副本。有文件权限时可选「文件」，Ctrl+Alt+0 直达或关闭任务文件。宽窗可拖动分隔线，窄窗点左上返回。输入区可打开模型设置、选择项目、查看权限。未选项目时，回形针会先让你选择已有文件权限的项目。

创意模式需发行版的 python3-pil 和可用字体。画布保存在本机状态目录的 creative 子目录。可添加文字、静态 PNG 或 JPEG，移动、重命名、导出新文件及从废纸篓恢复。仅支持简单单页画布。对于兼容的 Mac 快照，明确选择「另存基础副本」才会保存，副本不含原生编辑历史、同步和回执。复杂画布请在原应用中打开。

New Task, Task Center, Space and Creative share the sidebar. Space starts on Files. Switch to Toolbox in the header. In Space or task files, New Folder creates and opens one subfolder in the current authorized directory. Existing names are never replaced. In a text or Office preview, Duplicate copies the exact file contents in the same folder, adding a number if needed. The original stays unchanged. In a conversation, choose Task Inspector → Progress for status, recorded times and activity counts for the selected turn and earlier turns, eight per page. This also works without a project. Answer questions and review approvals in the conversation. When there are recorded writes, Changes lists files created or edited in this turn. Select a file to preview its current text only if it matches the recorded version. This is not a historical copy. With file access, choose Files or press Ctrl+Alt+0 to open or close task files. Drag its divider or use Back in a narrow window. The composer opens model settings, projects and permissions. Attaching before choosing a project lists only existing file grants.

Creative requires python3-pil and a supported font. Local canvases live under creative in the state directory. Add text or still PNG/JPEG images, move items, rename, export new files and restore from Trash. Only simple single pages are supported. Compatible Mac snapshots require explicit approval to save a basic copy without native history, sync or receipts. Open complex documents in their original application.

### 桌面查找

任务中心按当前任务和已归档分开，可查标题、提问和回答。按状态筛选后，点「选择」可批量归档或恢复。全选仅包含当前列表中可操作的最新轮次。运行中、有待处理操作或仅命中旧轮的任务不能批量变更。切换筛选会清空选择。内容、授权或状态有变时，请核对后重新选择。空间的工具箱仅列出本机可用工具，按 Esc 清空搜索。创意模式可以按画布名称或画布内文字查找。编辑中先返回画布列表，再返回进入创意模式之前的页面。

Task Center separates current and archived tasks. Search titles, prompts and answers. Filter by status and choose Select to archive or restore tasks together. Select all covers only eligible latest turns in the current list. Running tasks, pending actions and matches on earlier turns alone are excluded. Changing filters clears the selection. Review and reselect tasks after changes to content, permissions or status. Space lists installed tools only. Press Escape to clear tool search. Find canvases by title or text. Back returns from the editor to the canvas list, then to the page where you opened Creative.

### 本机阅读与另存 · Local reading and export

- Ctrl+F 在当前会话逐处定位，重按保留关键词。在任务中心、工具箱、画布列表或文件夹内优先聚焦该页搜索。文件夹仅筛选已列出的名称。点侧栏放大镜或按 Ctrl+Shift+F，在有权查看的未归档本机任务中搜索。空格分隔的词须出现在同一条消息或标题中，短语可加引号。按回车打开首项，点正文片段定位原消息。按 Esc 或点「完成」关闭搜索，不会结束临时聊天。已归档任务请在任务中心搜索。可把旧问答追加到当前可编辑草稿，仍需手动发送。有文件权限的项目会话可通过菜单将对话正文另存为项目根目录下的新 .md 或 .txt 文件。最多 4096 轮，正文和成品各 8 MiB，单次查找最多 256 字、1 万处匹配。不会额外导出工具参数和附件内容，已写入问答的文字仍会保留。
- 空间和任务文件可预览 UTF-8 文本（128 KiB）和 DOCX、XLSX、PPTX 正文（16 MiB）。已安装 python3-pil 时，还可只读预览静态 PNG、JPEG（不超过 12 MiB、单边 4096 像素、总计 800 万像素）。仅可编辑受支持的简单字段并在同一目录另存同格式新副本。截断预览只读，受保护、损坏或含复杂内容的文稿可能无法编辑或打开。不会还原全部排版，也不能用于脱敏。在项目会话点原消息旁的附件名即可只读预览，较早消息也可用。只读取当前仍获授权、版本可核验的原件。文件被替换、移走或缺少版本记录时，不能从同名文件恢复。新任务仍只可附加文本。若历史记录保留了完整的 PNG 或 JPEG 文件凭据，可通过可选的 python3-pil 预览静态图。

Ctrl+F focuses the current conversation search without clearing the query. In Task center, Toolbox, the canvas list or a folder, it focuses the local filter. Folder filtering covers only listed names. Use the sidebar magnifier or Ctrl+Shift+F to search authorized, unarchived local tasks. Words must match the same message or title. Quote a phrase to match it together. Press Enter to open the first result or select an excerpt to jump to that message. Escape or Done closes search without ending temporary chat. Search archived tasks in Task Center. Reuse appends to an editable draft without sending. Export messages to a new .md or .txt file in the authorized project root. Limits are 4096 turns, 8 MiB each for messages and output, 256 query characters and 10,000 matches. Messages retain their text. No separate tool payloads or attachments are exported.

Space and task files preview UTF-8 text up to 128 KiB or DOCX, XLSX and PPTX bodies up to 16 MiB. With python3-pil, view still PNG and JPEG files up to 12 MiB, 4,096 pixels per side and 8 million pixels in total. Edit supported simple fields in a new same-format copy in the same folder. Truncated views are read-only. Protected, damaged or complex files may be unavailable. This is a body preview, unsuitable for layout proofing or redaction. Select the attachment beside its original message, including in earlier messages, for a read-only preview. Current access and a verified original are required. Missing or replaced files cannot be recovered by name. New tasks still accept text attachments only. Historical PNG and JPEG files with complete version records can be previewed as still images with optional python3-pil.

### 新任务模式 · New task modes

在本机桌面新建任务，在输入区底部选「智能体」「聊天」或「计划」。选择与首页草稿一起保存。已开始的会话、后续轮次、排队和续办保留原模式。切换模式请新建任务。旧服务未声明模式时只提供原智能体。未支持无项目任务的旧服务仍要求先选项目。

- 智能体沿用项目权限和既有审批。
- 聊天可以提问、读取项目授权的文本。计划还可以列出项目文件并提交建议计划。两者均不能写入项目或运行命令。未提交计划的轮次会标为失败。
- 聊天和计划仅在本机工作台提供，浏览器不能列出、创建或停止这两类会话。远程任务的授权和能力不变。

Choose Agent, Chat or Plan in the desktop composer before starting a new task. The selection is saved with the home draft. Existing conversations, queued turns and resumed work keep their mode. Start a new task to change it. Older services retain Agent behavior and require a project unless they support unassigned tasks.

Agent uses existing project permissions and approvals. Chat can ask questions and read authorized text. Plan can also list project files and submit a proposal. Neither mode can write project files or run commands. A turn without the required plan submission fails. Chat and Plan are local to this desktop. Browser and remote tasks do not gain these modes.

### 移动或重命名 · Move or rename

在「空间 → 文件」或会话文件栏预览后，点「移动或重命名」。只在原项目的已有目录中操作，保留原扩展名。同名时可改名或明确选择「保留两份」，不会覆盖已有文件。选择保留两份会移动原文件并为移入的文件编号。若未发送的草稿仍使用此文件，请先在原项目取回草稿并移除附件。已发送的附件仍绑定原路径和版本。仅支持本人可写的普通单链接文件，系统和文件系统须支持不覆盖的原子改名。结果未确认时请核对两处目录，重新打开文件后再操作。

Open a preview in Space → Files or the conversation file pane and choose Move or rename. Use an existing folder in the same project and keep the extension. If the name exists, choose another name or Keep both to move the incoming file under a numbered name. Existing files are never overwritten. If an unsent draft uses this file, open the draft in its project and remove the attachment first. Sent attachments keep their original path and version. Requires a writable, single-link regular file you own and support for atomic no-replace renames. If the result is uncertain, check both folders and reopen the file before trying again.

### 桌面偏好 · Desktop preferences

从左下角齿轮进入「通用」。在设置里按 Ctrl+F 查找，回车定位第一项，Esc 清空搜索。只匹配设置名称和常用别名，不会搜索已填内容。深色外观保存后生效，语言在下次启动生效，启动时显式传入的 `--language` 和 `--theme` 优先。新任务默认模式仅用于尚无保存记录、内容或附件的新稿。已有会话和草稿保留原模式。所选模式不可用时须自行重新选择才能发送。

「数据与存储」统计本机数据库、画布和偏好文件大小，不扫描项目。点击「已归档任务」进入任务中心。临时聊天中不能通过此入口跳转。

Open General from the lower-left gear. In Settings press Ctrl+F to search, Enter to locate the first match, and Esc to clear. Only setting names and aliases are searchable. Values stay private. Dark appearance applies after saving. Language changes on restart. Explicit `--language` and `--theme` options take precedence at startup. The new task mode applies only to a fresh, unsaved draft without text or attachments. Conversations and saved drafts keep their mode. If a mode is unavailable, choose another before sending.

Data & storage shows sizes for local databases, canvases and preferences without scanning projects. Archived tasks opens Task center. This shortcut is disabled during temporary chat.

### 从预览追加到草稿 / Append from a preview

在新任务或本机普通会话打开「任务检查器 → 浏览器」，输入公开 HTTPS 网址。也可点消息里带下划线的网址，或在消息菜单选择「打开链接」。只读取静态正文。宽窗可在网页工具栏点「展开或收起浏览器」，不会重新加载网页。窄窗或展开后点左上角返回原稿。焦点在网页面板时按 Ctrl+F 查找，回车到下一处，Shift+回车到上一处。前进和后退会恢复阅读位置。仅支持 443 端口、至多 4 次重定向、1 MiB 响应和 15 秒读取。请勿输入含凭据或私人信息的链接。页面不会执行脚本或沿用登录状态。最近 12 页只留在当前面板，关闭或切换会话后清除。可继续的任务空闲时，选择文字后点「引用选文」，将选文和去掉查询参数及片段的来源追加到原草稿。发送前请核对网页内容。

From a new task or a local conversation, open Task Inspector → Browser and enter a public HTTPS address. You can also click an underlined address in a message or choose Open link from its menu. In split view, choose Expand or Shrink Browser without reloading the page. When expanded or in a narrow window, use Back at the top left to return to your draft. With focus in the reader, use Ctrl+F to find text, Enter for the next match and Shift+Enter for the previous one. Back and Forward restore your reading position. Requests use port 443 with up to four redirects, a 1 MiB response limit and a 15-second deadline. Do not enter links containing credentials or personal information. Scripts and signed-in sessions are unavailable. Up to 12 pages stay in the current panel until you close it or switch conversations. For an idle task that supports another turn, choose Quote selection to append text and its source without the query or fragment to your draft. Review it before sending.

在项目新任务或可编辑的项目会话中，打开「文件」或「空间 → 文件」中的同一项目。文本预览可「引用选文」或「引用全文」，Office 预览可「引用正文」。文件名和逐行引用会追加到草稿末尾，发送前可修改。已有会话中，文本预览的更多菜单可原样追加，Office 预览也可追加选文。新任务文字在项目间共用，附件仍按项目隔离。截断的预览不能引用，文件、权限或草稿变化后请重新核对。

In a new project task or an editable project conversation, open Files or the same project in Space → Files. Choose Quote selection or Quote full text for text files, or Quote Body for Office files. The filename and quoted lines are appended to your draft for review before sending. In existing conversations, the text preview’s More menu also lets you append without quoting. Office previews support Append selection. New tasks share draft text across projects, while attachments stay with their project. Partial previews cannot be quoted. Recheck changes to the file, access or draft.

### 会话行菜单 / Conversation menus

在侧栏或任务中心右键点击会话，或聚焦会话行后按 Shift+F10 或菜单键，即可打开「更多」。按 Esc 取消。多选时使用批量操作。仅有历史匹配、无法核对当前会话时请先打开查看。

Right-click a conversation in the sidebar or Task center, or focus its row and press Shift+F10 or Menu to open More. Press Esc to cancel. Use bulk actions while selecting tasks. Open older search hits to review them if the current conversation is unavailable.

### 确认计划 / Confirm a plan

在本机计划会话中核对建议，点击「确认并执行计划」后，主窗口进入独立的智能体任务。只提交已确认的计划，保留原会话的附件和未发草稿。执行沿用原项目范围和审批，无项目任务不会获得项目权限。从执行任务可返回原计划，从计划可查看执行进度。未收到确认时先回查原计划，确认尚未接单后再手动重试。旧版服务不显示执行入口。

Review the proposal in a local Plan conversation and choose Confirm and execute plan. The window opens a separate Agent task. Only the confirmed plan is submitted. Attachments and unsent drafts stay with the original conversation. Existing project limits and approvals apply. Tasks without a project gain no project access. Use Back to plan and View execution to switch between the two. If an acknowledgement is missing, check the original plan before retrying manually. Older services do not offer execution.

### 在文件管理器中打开 / Open in File Manager

允许文件访问的项目可从「更多」打开项目目录。在「空间 → 文件」或「任务文件」中预览文件后，可选「显示所在文件夹」。Floe 会复核授权及原文件，只把目录交给系统默认文件管理器。若系统没有目录处理程序，配置后可重试。

For a project with file access, open More → Open in File Manager. After previewing a file in Space → Files or Task files, choose Show Containing Folder. Floe rechecks access and the file version before passing only the directory to the default file manager. If needed, configure a directory handler and try again.

### 本机目标 / Local goals

新建任务时选「目标」，填写目标和 1 至 8 条验收条件，确认后开始。只提交确认框中的目标和条件，原草稿与附件保留。项目任务沿用原有权限和审批，无项目时无法访问文件或运行命令。每轮执行后最多进行一次只读核查，结果单列。请核对实际结果，逐项勾选后才能确认达标。

暂停后可编辑，继续会在原会话开始新一轮，不发送未发草稿。可以停止目标，移除目标会保留会话。未收到确认时先到任务中心查原任务。目标仅在支持此功能的本机桌面服务上提供，浏览器和远程设备无法操作。

Select Goal in a new task. Enter an objective and 1–8 criteria, then confirm. Only the confirmed goal and criteria are submitted. Drafts and attachments stay in place. Existing project permissions and approvals apply. Without a project there is no file or command access. Each cycle can run one separate read-only check. Verify the result and tick each criterion before confirming completion.

Pause to edit. Continue starts another cycle in the same conversation without sending the draft. You can stop a goal or remove it while keeping the conversation. If acknowledgement is missing, check Task center before retrying. Goals require a compatible local desktop service and are unavailable to browsers and remote devices.

### 待确认计划卡片 / Pending plan card

待确认的计划显示在会话顶部。展开「计划详情」可滚动核对全文。右上角关闭按钮只收起当前版本，点「查看待确认计划」可再次打开。收起不会批准计划、执行任务或清空草稿。切换会话后回来仍可查看，新版本重新展示。

Pending plans appear above the conversation. Expand Plan details to read the full plan. Close hides only this revision in the current window. Review Plan reopens it. Closing never approves the plan, starts a task or clears the draft. A new revision appears automatically.

### 移到工作区 / Move to Workspace

在侧栏或任务中心打开会话的「更多」，也可以右键或按 Shift+F10。选择「移到工作区…」，点选已有项目或「个人任务」即可移动。同名项目显示目录后缀。移动保留各轮正文、顺序、标题、置顶、模式和文字草稿。文件不会移动，项目授权不会复制。再次发送时使用新位置已有的权限。个人任务没有项目文件或命令权限。

仅支持本机已完成、未归档的纯文字智能体和聊天会话。整条会话中有附件、文件工具、未处理请求、排队、计划、目标或网页来源时不能移动。确认前若草稿、版本或授权变化，请核对原会话后重新选择。网页和远程设备无法移动或读取这些本机会话。

From a conversation in the sidebar or Task center, open More, right-click or press Shift+F10. Choose Move to Workspace, then select an existing project or Personal Task to move immediately. Folder suffixes distinguish matching project names. All turns keep their text, order, title, pin, mode and text drafts. Files stay in place and project permissions are never copied. The next message uses the destination’s existing permissions. Personal tasks have no project file or command access.

Only completed, unarchived local text conversations in Agent or Chat mode are eligible. Attachments, file tools, pending requests, queued work, plans, goals or web origins anywhere in the conversation prevent a move. If a draft, revision or permission changes, check the conversation and choose again. Browsers and remote devices cannot move or read these local conversations.

### 复制代码 / Copy code

在本机会话的消息或回答中打开「更多」，选择「复制代码」。有多段代码时，先按顺序和语言选择一段。只复制已闭合的非空代码块正文，保留缩进和换行。

Open More on a message or reply in a local conversation and choose Copy code. For multiple blocks, select one by number and language first. Only the contents of a complete, nonempty block are copied, preserving indentation and line breaks.

### 阅读更早消息 / Earlier messages

本机会话超过最近八轮历史时，滚到记录顶部，点「加载更早的消息」。每页最多八轮。用左右箭头翻页，点「最新消息」直达最近一轮。长消息可点「查看完整轮次」。在窗口内切换查找或返回会话时保留阅读位置。翻页不会增加发送给模型的内容。

Scroll to the top of a local conversation with more than eight prior turns and choose Load Earlier Messages. Use the arrows to page through up to eight turns at a time, or choose Latest message to jump to the most recent turn. Choose View full turn for a long message. Your reading position is kept when you search or return in the same window. Paging does not expand the model context.

### 在新任务中编辑 / Edit in New Task

本机 Agent 或聊天会话的最新一轮失败后，在输入区上方点「在新任务中编辑」。Floe 会在原项目和模式下填入本轮提示词。个人任务仍不选项目。检查、修改后再手动发送，原失败记录保留。

首页文字草稿在项目间共用，附件按项目分开。原会话或首页已有草稿、附件或待发内容时不会覆盖。无法核实原输入、原任务带附件或模型与权限已失效时，请自行新建任务。中断任务仍按原流程核对续办。

If the latest turn in a local Agent or Chat conversation fails, choose **Edit in New Task** above the composer. Review the original prompt in the same project and mode, then send it manually. Personal tasks stay outside projects. The failed run stays in history.

New tasks share one text draft across projects. Attachments stay with their project. Floe won’t overwrite drafts, attachments or pending messages. Start a new task yourself if the original input can’t be verified, the failed run had attachments, or the original model or access is unavailable. For interrupted runs, use the existing review and resume flow.

## 定时任务 · Scheduled Tasks

在本机已完成的智能体或聊天会话中，打开「任务检查器 → 定时任务 → 新建定时任务」。单独填写下一轮的内容与未来 366 天内的本机时间。选择仅一次或每隔 1–168 小时，点「确认安排」。每个会话保留一项安排，未发草稿不会成为任务内容。项目和个人会话沿用各自的权限，工具审批仍须本人处理。

从「任务中心 → 定时任务」可查看当前范围内未归档会话的安排。点标题查看安排和最近运行，点「打开会话」进入对应会话。返回任务中心保留搜索和筛选。多选时先点「完成」。

再次打开可看下次执行、已跳过的时段和上次执行状态。暂停或取消只影响之后的安排，已入队的任务可在会话里停止。恢复重复安排只取未来的时段。归档自动暂停，移到其他工作区前请先取消，删除会话或撤回项目授权会清除安排。手动续轮、换模型、换根或上次未成功时，需核对后在最新轮重新安排。

仅原有本机执行服务运行时触发。关闭桌面后，服务仍在运行才可继续。停止服务、休眠或轮询中断超过 15 秒时，跳过已过期的时段，不补发。重复间隔按实际小时计算，夏令时可能改变当地显示时刻。断电后已入队但中断的轮次不会自动重放。

In a completed local Agent or Chat conversation, open **Task Inspector → Scheduled Tasks → New schedule**. Enter separate instructions for the next turn and a local time within 366 days. Choose Once or repeat every 1–168 hours, then select Schedule. Each conversation keeps one schedule. Unsent drafts stay separate. Personal and project conversations keep their original permissions and tool approvals.

Open **Task center → Scheduled Tasks** to see schedules for unarchived conversations in the current scope. Select a title for details and recent runs, or choose Open chat to go to the conversation. Returning to Task center keeps your search and filters. In selection mode, choose Done first.

Reopen the panel to see the next run, skipped time and last result. Pause and Cancel schedule affect future runs only. Stop queued work from the conversation. Resuming a repeat skips elapsed times. Archiving pauses a schedule. Cancel it before moving the conversation. Deleting the conversation or revoking its project removes the schedule. After a manual turn, a model or folder change, or a failed run, review the latest turn and schedule again.

The existing local execution service must stay running, even if you close the desktop. Times missed during shutdown, sleep or a polling gap over 15 seconds are skipped. Intervals use elapsed hours, so local times may shift with daylight saving. Interrupted turns are never replayed automatically after a restart.

## 继续与重试 · Continue and Retry

本机智能体和聊天会话的最新一轮，如果模型明确报告达到输出长度上限且有可见文字，可点输入区上方或回答菜单中的「继续」。它会接着原回答生成，不把续写指令写成用户消息。普通结束、断流或旧核心未提供原因时，不推断截断。你手动停止已发出的纯文本请求后，可以点「重试」。它仅重用原请求和此前的会话上下文，保留已显示的文字，另起一段展示新回答。

每次须主动点击。生成期间可停止，不能使用工具、排队或引导。草稿和未发附件不会提交。涉及附件、工具、指引、待发项或无法确认归属时，请先核对原消息及操作后新建任务。计划、目标、临时聊天、网页和远程任务不支持此操作。失败编辑和中断续办沿用原入口。

In the latest local Agent or Chat turn, choose **Continue** above the composer or in the answer menu when the provider explicitly reports an output limit and the reply contains visible text. The continuation instruction stays out of the conversation. A normal finish, a disconnected stream or an older engine without a reason does not offer Continue. After manually stopping a plain text request, choose **Retry** to send the original request with its preceding context. The previous text stays visible and the new answer starts separately.

Each attempt requires a click. You can stop it. Tools, queueing and guidance are unavailable during recovery. Drafts and unsent files stay separate. If files, tools, guidance or queued messages are involved, or the request cannot be verified, review the original message and actions before starting a new task. Plan, Goal, temporary, web and remote conversations are excluded. Failed prompt editing and interrupted task review keep their existing entry points.
