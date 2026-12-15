# Floe Mac 工作台与 iPad 功能对照（按用户流）

> 第 24 节记录 Mac 1.11.25 与 iPad 1.8.77（398）的工作流对照。第 1–11 节为历史基线，第 12 节起记录各版本的增量。
>
> - iPad 基线：`origin/main` = `6165fd01eaf181e97db2feff9326f7a8f4c53458`（`git show origin/main:<path>` 取证）。
> - Mac 基线：同一提交的已发布标签 `floe-mac-v1.11.0`（appcast build 30，bundle `org.floeagent.macbridge`，`FloeMac/project-ota.yml`；正式数据目录 `~/Library/Application Support/Floe Mac Agent/floe.sqlite`）。
> - 下表记录 1.11.0 的源码基线。后续发布的增量记录从第 12 节开始。

状态图例：✅ 已按源码实现　⚠️ 部分实现　❌ 未实现　➖ 双端均无　? 源码无法判定

## 总览

| # | 用户流 | iPad (main) | Mac (v1.11.0) | 差距结论 |
|---|---|---|---|---|
| 1 | 项目任务受理 | ✅ | ✅ | 基本对齐 |
| 2 | 模式选择器 / harness | ✅ | ⚠️ | Mac 无评测 harness、无临时聊天 |
| 3 | 模型配置 | ✅ | ✅ | 基本对齐（Mac 无本地模型组） |
| 4 | 文件附件 | ✅ | ✅ | 基本对齐 |
| 5 | 图像/视频创作 | ✅（含 MediaV2 编辑引擎） | ⚠️ | Mac 画布为简板、无图像编辑引擎 |
| 6 | 权限 / 自动审批 | ✅ | ✅ | 基本对齐；协调器新增 3 项均缺 |
| 7 | 提示词编辑/重试/回退 | ⚠️ | ⚠️ | 双端均无 rewind、无"编辑已发送消息" |
| 8 | 上下文保留与历史 | ✅ | ⚠️ | Mac 无全局会话内容搜索 |
| 9 | Space = 文件管理工具箱 | ✅ | ⚠️ | Mac 有文件列+工具箱格，无 iPad 式富媒体库 |
| 10 | 设置面 | ✅（约 22 项） | ⚠️（4 页） | 多数 iPad 设置项 Mac 未对应（部分可能不适用） |

---

## 1. 项目任务受理 ✅/✅

**iPad**：`ConversationCenter.startTask(goal:…)`（`FloeAgent/FloeApp/Remote/ConversationCenter.swift:5769`）；目标模型 `GoalModels.swift:173`（`ConversationGoal`/证据与标准/完成裁决）；计划 `PlanningModels.swift`（`ConversationMode` chat/plan/goal）；子任务 `SubagentRunner.swift:108`、`DelegateTool.swift:22` + `DelegateWaitTool`、`ChildRunStore.swift:56`；任务提问 `UserQuestionTool.swift`（`"user.ask"`）+ `UserQuestionCoordinator` + `UserQuestionCenter.swift:18`；命名 `TaskTitlePrompt.swift`；状态 `RunStore` + `MoreView.swift` Runs 列表 + `TaskScheduleSheet.swift`。

**Mac**：`HostAgentWorkspace.send(_:workspaceID:mode:criterion:)`（`FloeMac/Sources/FloeMacHost/HostAgentWorkspace.swift:1376`）；任务中心 `MacWorkspaceTaskCenter.swift:10`（标题/目标搜索、当前/已归档、停止/删除）；目标卡 `goalCard` + `editGoal`/`confirmGoal`/`continueGoal`；计划复核卡直接复用 iPad `ThreadPlanReview`，`acceptPlan` 后可再运行；子任务 `HostChildSubagentController.swift:73` + `MacChildTasksView.swift:4`（含逐项取消）；提问 `FloeMacSelfQuestionToolExecutor` + 复用 `UserQuestionCardView`，回答/拒绝/草稿 + `MacQuestionHistoryView`；命名 `MacTaskNaming.swift:9`（辅助文本模型流式生成，20s 超时）。

**结论**：结构对齐。Mac 任务中心的置顶/重命名/清空归档在当前工作树未提交改动中补齐（ shipping 版经由侧栏上下文菜单完成）。

## 2. 模式选择器 / harness ⚠️

**iPad**：执行模式枚举 `AgentExecutionMode`（agent/chat/plan/goal，`ThreadComposerView.swift:25`），选择器 `FloeComposerModeMenu`（`Design/FloeTheme.swift:271`）；运行时 harness `Sources/FloeAgentRuntime/Harness.swift`（`HarnessState`、`HarnessBudgets`、快照、`AgentRuntimeHarnessBridge:550`）；UI 测试 harness `WorkbenchUITestHarness.swift:28`（`--ui-test-workbench-fixture` 等入口，`App/FloeAgentApp.swift:186`）。

**Mac**：宿主模式仅有 **Agent / Bridge** 两种启动模式（`FloeMacBridge/Sources/FloeMacBridgeApp/FloeMacBridgeApp.swift:116`，持久化 `floe.mac.launchMode`）；任务模式 chat/agent/plan/goal（`HostAgentWorkspace.swift:122`）+ 复用 `FloeComposerModeMenu`。工具箱是 Space 页/独立窗口，不是模式。

**差距**：❌ Mac 无 harness/评测模式；❌ Mac 无 iPad 的临时聊天（RAM 只读天花板，`ConversationCenter.swift:802` `temporarySession`、`temporaryToolCeiling:1180`）。

## 3. 模型配置 ✅/✅

**iPad**：`Settings/ProvidersSettingsView.swift` → `FloeApp/Providers/ProviderListView`、`ModelPickerView`；GRDB 存储 `Sources/FloePersistence/ModelConfigurationStore.swift:99`；密钥 `CredentialStore` + `KeychainSecretStore`；iCloud 同步 `Sources/FloeSync/ConfigSyncEngine.swift` + `FloeSyncCore/ConfigMerge.swift`；辅助模型 `AuxiliaryModelsView.swift`；适配层 `Sources/FloeProviders/`。

**Mac**：`MacProviderSettingsView.swift:18`（账号↔多模型分组，`HostProviderAccount.swift:5`）；会话级模型记忆（`applyComposerRun:2453`，随会话最近运行恢复）；辅助模型 `MacAuxiliaryModelsView.swift:23`（命名/视觉/审批审阅）；iCloud 同步 `MacICloudModelSync.swift:56`（CloudKit `iCloud.org.floeagent.ios`，发布时剥离密钥）；单模型选项 `MacProviderOptionsView.swift:5`（工具名兼容、自定义头、推理力度、主选择器隐藏）；图像/视频账号独立 Keychain（`MacImageGeneration.swift:168`、`MacVideoGeneration.swift:126`）。

**差距**：⚠️ Mac 选择器明确排除本地/端上模型（`MacCloudModelEntry.accepts`），iPad 有 MLX 本地模型组；其余对齐。

## 4. 文件附件 ✅/✅

**iPad**：输入侧 `ThreadComposerView`（`attachments`、`registerPicked`）；注册 `Files/FilesCenter.swift:26`（安全域书签）；气泡/打开 `UserMessageBubble.swift`、`ChatAttachmentOpen.swift`；文档摄取管线 `DocumentIntake/`（队列/路由/存储）；Space 文件 `Space/PersonalContentService.swift`；草稿 `ComposerDraftStore.swift:65`。

**Mac**：`stageAttachments(_:)`（`HostAgentWorkspace.swift:1145`，只读安全域书签、`O_NOFOLLOW` 有界读取、SHA-256、类型嗅探、分档大小上限）；草稿 `MacWorkspaceDraftStore.swift:10`（`drafts.json`，文本 1MB/文档 32MB 上限）；读文档工具 `workspace.readFile` / `workspace.readDocument`（PDF/DOCX/RTF 文本层）；Space 文件 `MacWorkspaceFilesView.swift:104`（书签根目录、改名/删除/导入/导出、Quartz 预览、32KB 轻量文本编辑、原子保存）。

**差距**：⚠️ Mac 无 OCR 附加入口（OCR 在文档工具内）；无 iCloud Drive 浏览集成。整体可用性对齐。

## 5. 图像/视频创作 ✅/⚠️

**iPad**：工作台 `Workbench/MediaWorkbenchView.swift` + `WorkbenchCenter.swift:90`；**MediaV2 原生编辑引擎** `Workbench/MediaV2/`（约 50 个文件：扩图/重绘/形变/调色/HDR/视频动效/矢量文字/人声分离等，`MediaV2Session.swift` 598 行）；AI 生成抽屉 `WorkbenchAIDrawer.swift`/`WorkbenchAIBridge.swift` → `MediaGenerationService`（`Platform/BackgroundRunCoordinator.swift:7068`）；持久任务 `MediaGenerationJobStore`；原生处理 `Sources/FloeImages/ImagePipeline.swift`、`Sources/FloeMedia/MediaCore.swift:347`；视频时间线 `WorkbenchVideoPanels.swift`。

**Mac**：图像生成 `MacImageGeneration.swift:16`（预设/参考图转编辑操作/防重复计费提交/200 条历史）；图像工作台 `MacImageWorkbenchView.swift`；视频生成 `MacVideoGeneration.swift:22`（持久异步作业、轮询、512MB 有界下载、mp4/webm 嗅探、重开恢复、取消）；视频工作台 `MacVideoWorkbenchView.swift`；创作库 `MacCreativeLibrary.swift:9`（`CanvasProject` 编解码与 iPad 相同，三页创作工作台 `MacCreativeWorkbenchView`）。

**差距**：
- ❌ **Mac 无 MediaV2 等价物**（无扩图/调色/人声分离等原生编辑流）。
- ⚠️ Mac 画布为**简板**：`MacCreativeLibrary.swift:196-204` 明确拒绝含 `canvasKitState`、笔迹 `strokes`、`pencilDrawingData`、连线 `connections` 的 iPad 工程（抛 `mac.creative.unsupported`）；无 Pencil 编辑/连线/脑图渲染。

## 6. 权限 / 自动审批 ✅/✅ + 三项新缺口

**iPad**：`Settings/AgentPermissionsView.swift:16`（默认模式 human/approvalModel/fullControl，Full Control 需 LocalAuthentication `authenticateFullAccess:137`）；策略 `Sources/FloeModels/TaskPolicy.swift:85`（`TaskApprovalMode` ask/automatic/fullAccess + 每会话工具/路径/网络/凭证天花板）；审批卡 `Chat/ApprovalCardView.swift:85`（可折叠 diff/证据）；持久授权 `Sources/FloeSecurity/ApprovalGrantStore.swift:9` + `ApprovalDecision.swift:111`；灾难动作闸门 `CatastrophicActionGate.swift`。

**Mac**：`MacPermissionsSettingsView.swift:18`（默认审批模式、审阅模型、Full Access 说明；`authorizeFullAccess` 走 `LAContext`，`HostAgentWorkspace.swift:372`）；审批卡 `MacWorkspaceApprovalView.swift:9`（复用 iPad `ApprovalCardView`，文件作用域 once/任务文件/项目文件 → `FloeMacFileGrantScope`，证据预览）；策略 `MacTaskApprovalPolicy.swift:9` → **共享 iPad `TaskApprovalPolicyFactory`** + 可选 `ApprovalModelBackend` 审阅；已存授权 `MacSavedApprovalGrantsView`；按任务持久模式 `setTaskApprovalMode`。

**差距（含协调器 2026-11-21 新增范围）**：
1. ❌ **macOS 原生 exec 三级风险**：已提交 Mac 源码中无 `exec.shell`/风险分级实现（`git grep origin/main` 无命中）。
2. ❌ **工作区外审批 / Full Access 跨边界**：Full Access 审批模式已存在，但无"跨越工作区边界需审批"的流程；iPad `TaskPolicy` 的路径天花板语义在 Mac 侧未见对应。
3. ❌ **非前台 KimiCU**：已提交 Mac 源码无 KimiCU 相关实现。
4. ⚠️ Mac 无自动审批决定的审计日志查看器；授权粒度为 文件+操作+任务/项目，无通配。

## 7. 提示词编辑 / 重试 / 回退 ⚠️/⚠️

**iPad**：编辑未发送/排队输入 `ThreadDetailViewModel.editPendingInput`（`:2082`）+ `RunningInputStore`；重试 `ConversationCenter.retry`（`:9472`）、`ThreadDetailViewModel.retry`（`:2132`，失败/中断/检查点态可继续）；失败重试按钮 `ErrorEventView.onRetry`；计划重跑 `retryConfirmedPlan`（`:2225`）；目标编辑 `editGoal`（`:2379`）。

**Mac**：输入编排 `editFailedInput`（`HostAgentWorkspace.swift:1249`，失败提示恢复进输入框）、排队行内编辑 `MacQueuedInputEditor`（`editQueued:2124`）；运行中转向 `steer`（`:2354`）+ 持久排队输入（编辑/排序/移除/提升为指导/降级，`enqueue:2060`）；计划确认卡重跑、目标续跑。

**共同缺口（双端 ➖）**：
- ➖ **rewind / 回退到某条消息分叉**：双端源码均无（`rewind|forkTo|branchFrom` 在 `FloeMac/Sources`、`FloeAgent` 均无用户流实现）。
- ➖ **编辑已发送消息**：双端均无；仅失败运行/未发送队列可编辑。
- ➖ **逐条助手消息"重新生成"**：双端均无独立实现（仅有按 run/plan 粒度重试）。

## 8. 上下文保留与历史 ✅/⚠️

**iPad**：GRDB 持久 `Sources/FloePersistence/DatabaseManager.swift:93` + `SQLiteConversationStore`/`SQLiteRunStore`/`ConversationPromoter`（临时→正式提升）；全局历史搜索 `Chat/ConversationSearchView.swift` → `IntelligenceStore.conversationSearchMatches`（`Sources/FloeAgentRuntime/IntelligenceStore.swift:1586`）；会话内查找 `ThreadSearchBar`；提问历史 `UserQuestionStore`；上下文引擎 `ContextEngine.swift`（预算/压缩/保护）；批量管理 `ConversationBatchManagementView`。

**Mac** 使用 `floe.sqlite` 持久化会话，通过 `HostAgentDatabase.swift` 校验数据库与目录权限。重开应用时恢复最近的会话和项目。会话内按 ⌘F 打开共享的 `ThreadSearchBar`，由 `ThreadSearchModel` 定位消息。任务中心、侧栏标题搜索、`MacQuestionHistoryView` 和经凭据过滤的 Markdown 导出各自保留原入口。

**1.11.0 的差距**：当时只能搜索本会话和任务标题、目标。1.11.2 已增加跨会话正文搜索及原消息定位（第 13 节）。会话可按项目、置顶和归档组织。

## 9. Space = 文件管理工具箱 ⚠️

**iPad**：Space 富媒体库 `Space/PersonalContentService.swift`（文件夹、移动、回收站 `PersonalLibraryTrash`、`PersonalRecentlyDeletedView`、预览 `PersonalLibraryPreview`）；工具箱 `Space/Toolbox/ToolboxRootView.swift` + 模块 `FloeAgent/Modules/FloeToolbox/Sources/FloeToolboxCore/ToolCatalog.swift:5`；Agent 可用工作室工具 `Space/StudioAgentTools.swift`（`registerStudioAgentTools:1751` 注册进 `ToolRunnerRegistry`）。

**Mac**：文件列 `MacWorkspaceFilesView.swift:104` + 工具箱格 `MacWorkspaceToolboxView.swift:6`/独立窗口 `MacToolboxWindowController`；工具目录 `FloeMacToolbox` 包（终端、VNC、浏览器、HTTP/WebSocket/MQTT、USB 串口、网络诊断 ping/traceroute/DNS/端口/局域网/Wi-Fi；水平仪/运动/指南针/测量/气压计在 Mac 上为空视图）。

**差距**：⚠️ Mac 无 iPad 式富媒体库（全工作区文件夹/回收站/最近删除）；文件范围限单一书签根目录。按用户方向"Space=文件管理工具箱"，Mac 骨架已就位，缺富媒体库语义。

## 10. 设置面 ⚠️

**iPad**：`SettingsRootView.swift:15` 约 22 个分区（通用、提供方、辅助、本地模型、权限、Apple 能力、隐私、执行环境、后台执行、文件、同步、远程、用量、数据管理、诊断、更新、GitHub、网页搜索、浏览器、内部提示词、反馈、许可证等）。

**Mac**：统一设置 `UnifiedMacSettingsView` 4 页：通用（外观/默认模式/答案核验）、模型（提供方+媒体账号+辅助+iCloud+选项）、权限、Bridge（配对管理、更新、存储清理、屏幕录制/辅助功能权限行）。

**差距**：⚠️ Mac 未对应项：本地模型、执行环境管理、后台执行、网页搜索/浏览器、用量统计、数据管理/存储优化、诊断导出、更新通道、反馈、远程连接等。其中部分对 macOS 可能不适用，需产品裁决，不计入已实现。

## 11. 存储与身份（实现路径证据）

- iPad：`DatabaseManager`（GRDB `DatabasePool`）；iCloud 容器 `iCloud.org.floeagent.ios`。
- Mac：`~/Library/Application Support/Floe Mac Agent/floe.sqlite`（`HostAgentDatabase.swift:10-14`，`namespace == "org.floeagent.macbridge"`）；CloudKit 同容器、按账号哈希分库（`MacICloudModelSync.swift:37`）；草稿 `Drafts/drafts.json`，媒体 `Images/`、`Videos/`、`Canvases/`。

## 12. Mac 1.11.1 增量验收

- 从 Mac App 新建两个未指定项目的会话，通过本机模型协议样例触发真实 `exec.shell`。内核返回 Darwin，会话文件分别保存，重新打开第一条会话能找回原文件。
- 拒绝工作区外操作后文件未变，单次批准后写入成功。普通工作区执行通过符号链接读取相邻文件时也被系统拦住。完全访问模式下，测试命令在当前账户权限内直接写入同一文件。
- 使用已授权的 Kimi CU 0.6.8，在一个后台 AppKit 测试窗口实际填写文本、点击按钮并读取窗口截图。按钮计数和输入值已在目标端确认，全程目标窗口未成为前台。其他应用的控件和系统对话框行为可能不同。
- 该版本记录的三个缺口中，跨会话正文搜索在 1.11.2 加入，临时聊天在 1.11.4 加入。完整创意编辑仍有差距。

## 13. Mac 1.11.2 工作台与设置

- **查找旧消息**。侧栏输入关键词后可进入「搜索会话正文」。任务中心在当前或归档范围内复用 iPad 的可见消息搜索，显示匹配片段；当前任务的命中项可以定位到原消息。返回任务中心会保留本次检索条件。归档任务可先恢复再打开。
- **继续已有任务**。会话开始后，输入栏保留会话文件夹或项目入口；右键自己的消息可放入输入框，已有草稿可追加。助手回复支持直接复制。
- **配置任务**。模型尚未配置时可从输入栏进入设置。权限页集中显示默认审批、Agent 操作开关、审批模型及系统授权入口；运行期间可切换该会话后续操作的审批模式。当前待审批卡仍需处理。
- **设置导航**。提供方、辅助模型、图像和视频配置可直接进入；通用设置可选择运行中输入是排队还是引导。Bridge 页继续使用同一套配对和更新设置。
- **仍待对齐**。一次性临时聊天、完整的画布/媒体编辑和空间文件的最近删除仍有差距。同步本轮暂缓。

## 14. Mac 1.11.3 模型供应商与会话附件

- iPad 的 `ProviderListView` 按对话、生图和视频组织账号，`ProviderEditorViewModel` 在首次保存可用模型时填写对应的空默认项。Mac 采用这两个操作顺序，并复用 `ProviderCatalogServiceRole`、供应商表单规格和媒体适配器。Mac 安装包与 iPad 使用同一份 ProviderCatalog.json，火山 Agent Plan 与阿里 Token Plan 可使用随包模型候选。
- Mac 设置中的「模型供应商」集中管理三种用途。添加、发现模型、按模型启停和默认模型选择均基于同一份账号目录。创作工具可以仅为本次生成选模型，参数和凭据跟随实选账号；更改默认项后，已提交视频继续按原账号恢复。旧版单独保存的媒体配置可继续使用。
- 会话输入框可从 Finder 粘贴文件，从剪贴板粘贴截图，也可用系统照片选择器添加图片。导入图片归属当前会话并沿用现有附件草稿。移除外部文件附件保留原件。
- 临时聊天、完整的画布编辑工具和空间的最近删除仍待对齐。当前版本的媒体请求覆盖共享适配器支持的能力；供应商实际支持的模型和参数取决于所选服务。


## 15. Mac 1.11.4 会话浏览与子代理

- 会话链接和浏览器入口在工作台中打开 WebKit 页面。返回后继续编辑原会话草稿，已打开的任务各自保留临时浏览状态。空间中的项目或会话 HTML 可以连同目录内的图片、脚本和样式交互预览。
- Chat、Plan 和 Agent 的主任务可调用 `web.fetch` 在后台读取公开 HTTPS 页面。Mac 和 iPad 复用同一套网页正文提取和分页逻辑。后台读取独立于浏览器登录状态。
- 个人会话和项目任务均可派发独立执行的子代理。沿用共享的派发、等待、逐项取消和持久记录。父任务中可检查完整结果、失败或中断说明，重新打开会话后仍可查看。子代理通过父任务逐次授权，沿用其工作区、工具范围和当前审批模式。
- 会话消息附件使用系统快速查看，可在预览中定位访达原件。展开输入框编辑长草稿时，完成、发送和运行中追加输入沿用原会话操作。
- 新任务右上角提供临时聊天。消息、运行和草稿归属同一内存会话；实际切换目的地时同步撤销。主动保留通过共享的 `ConversationPromoter` 在同一个事务中保存首次使用的模型、消息、运行及归属。已用签名 Debug App 验证首次保存、失败回滚及重试、进入临时聊天后用 ⌘N 离开。
- 任务导出保留现有 Markdown，增加纯文本和 iPad 共用的 JSONL。结构化导出包括持久化的工具事件、用量和附件引用。空间和任务文件栏可新建文件夹、重命名、移入系统废纸篓，并从本应用的「最近删除」恢复。
- 设置里的网页搜索使用 iPad 的供应商目录和搜索服务；配置与停用即时影响后续搜索。用量统计直接编译 iPad 既有页面并使用同一 SQLite 汇总查询。两页已从 Mac 的 ⌘, 设置窗口实测打开。

## 16. 1.11.4 主工作台对照

| 用户操作 | Mac 当前入口及范围 |
| --- | --- |
| 窗口、键鼠和触控 | 主窗口共用 iPad 的侧栏行、输入标签和审批卡。常用按钮使用 44 点目标，项目展开、打开、新建分开命中，次级操作常显。输入选项按实际宽度换行；设置按窗口宽度采用左右分栏或逐级导航。 |
| 新建、组织和找回任务 | 新任务可直接开始，会话有私有文件夹，也可指定项目。侧栏支持置顶、归档和按标题筛选；「搜索会话内容」跨会话检索正文并定位原消息。 |
| 发送和继续任务 | 输入栏提供模型、模式、审批和附件。Chat、Plan、Agent、Goal 沿用共享运行时和模式限制。计划确认、目标、运行中输入、审批结果和子任务记录跟随原会话。普通失败或中断任务可从历史发起下一轮，不自动重放先前动作。 |
| 从会话发起另一项工作 | 独立任务使用单独的会话记录、初始消息和工作区。可按权限检索其他任务；子代理通过主任务审批执行原生工具。 |
| 文件、附件和浏览器 | 「空间」集中管理文件和工具箱。任务文件栏可编辑、预览本地网站、定位原件和恢复删除。支持在同一工作区移动文件或目录、制作普通文件副本。会话网页链接回到同一份草稿。 |
| 模型配置、辅助模型和创意 | 对话、生图和视频归属供应商设置。辅助模型中可控制 Agent 是否自主选生图模型；默认沿用用户选定的生图模型。创意工作区仍有独立的生成和画布入口。 |
| 偏好设置与控制 | ⌘, 打开总设置。Bridge 有自己的标签页；设置同时提供权限、网页搜索和用量统计。 |
| 保存与导出 | 个人及项目任务可重开。临时聊天在保留前留在内存。已保存会话支持纯文本、Markdown 和与 iPad 共用的 JSONL 导出。 |

本轮仍可复现的差距包括运行中追加附件、从输入栏直接识别文字、端侧模型选择和完整画布编辑。Mac 的本机命令授权按次审核，已记住的授权主要覆盖文件操作；系统快捷指令及部分权限管理设置也没有 iPad 对应入口。同步及 3D 导演台按本轮范围暂缓。终端、VNC 和后台电脑操作的实际能力取决于目标连接及 macOS 已授予的权限。

## 17. Mac 1.11.5 主工作台增量

- 「模型供应商」沿用 iPad 的目录、搜索筛选和签名校验。下载的目录与实际保存账号使用同一份数据，账号列出模型仍按供应商自己的接口执行。失败任务可查看模型错误和原消息，并从设置调整连接。
- 两个会话同时输出时可以用 ⌘N 新建任务。草稿按会话保存，后台回包不会切换当前会话。任务中心复用 iPad 的选中、批量归档和恢复逻辑。
- 运行中引导和排队消息使用同一份附件记录，重开后仍可从消息看到原附件。输入栏可把已添加图片中识别的文字插入草稿。
- 浏览器从任务右上角的检查器菜单或消息链接打开。应用内回退保留原任务和未发送草稿。「空间」继续聚合文件管理和工具箱。

逐项对照仍发现的缺口包括异常退出后恢复待回答卡、浏览器下载与跨启动保留网页状态、按任务记住非文件工具审批、项目整理、部分诊断页面以及完整创意画布。

## 18. Mac 与 iPad 共用基础组件

基础流程以 iPad 的实现为源。Mac 构建直接编译共用组件，原生宿主负责窗口、菜单、键鼠、文件授权和本机工具。更改通用行为时从共用源修改，并用两端相同的输入检查结果。

| 基础流程 | 共用实现 | Mac 接入 |
| --- | --- | --- |
| 会话消息与历史 | `ThreadTimeline`、`ThreadTranscriptViewport`、`ThreadHistoryPaging` | 从当前任务读取同一套分页数据，接入 Mac 的文件预览、工具和审批。 |
| 会话内查找 | `ThreadSearchModel`、`ThreadSearchBar` 和共用消息搜索索引 | ⌘F 打开查找栏。搜索跳转、翻页和流式更新由共用组件保持位置。 |
| 模型供应商选择 | `ProviderCatalogPicker` 和现有 `FloeProviders` 目录 | Mac 设置页提供原生窗口和字段。目录行、筛选、选择及刷新按钮共用。 |

原生工具的进程、文件和桌面授权由 Mac 宿主提供，并使用共用运行时的工具和审批契约。

## 19. Mac 1.11.7 工作台基础组件

- 模型菜单和排队、引导的发送提示由两端直接编译同一份组件。Mac 输入区按模型、推理、项目、模式、运行中发送和权限排列，窄窗口按原顺序换行。
- 草稿确认按会话和文本版本处理。普通发送、排队和引导只清除提交时捕获的草稿。切换会话和发送时的重新编辑走同一个规则。
- 任务中心使用与 iPad 历史页相同的任务行布局和批量勾选控件。Mac 宿主管理会话路由、归档和恢复。
- 文件工作台共用 iPad 的文本分类和 UTF-8 解码。Mac 负责打开授权路径、拒绝跨工作区的异步回调以及核对文件版本后保存。

## 20. Mac 1.11.8 项目、提问与浏览器

- 侧边栏项目菜单和「空间」的文件夹菜单提供项目改名、访达定位和项目任务列表。改名更新现有记录，保留文件夹绑定、任务归属和权限。任务中心沿用共用的历史呈现与消息检索，项目过滤在数据库限制结果数之前生效。
- 重新打开意外中断的任务时，通过共用的持久化提问协调器读取原问题和草稿。回答由原任务、运行、请求、问题与修订号共同确认，已保存的答案保留在原运行记录。打开任务是一次历史读取，继续执行仍需用户主动选择。
- 会话浏览器按任务保存地址，打开浏览器时恢复。保存 PDF 或图片使用 iPad 的 `BrowserDownloadService` 和当前会话的 WebKit 登录态。Mac 的保存面板负责选定文件位置，浏览器显示进度、取消与完成结果。

## 21. Mac 1.11.9 原任务续跑和文件产出

- 对照 iPadOS 1.8.68（389，`56b8e3303`），普通任务续跑使用共用的 `ConversationRunService.resumePrepared` 和会话模式判定。Mac 依据原运行、模型、工作区和持久化提问确认续跑资格，重新使用当前任务权限。需要核实执行结果的工具调用保留在历史里供用户检查。
- `workspace.publishOutput` 共用 iPad 的工具参数、快照、摘要和清理流程。Mac 使用当前工作区的文件授权读取原件，由工具结果记录保存版本。任务删除时清理本任务产出的快照，工作区原件仍由「空间」管理。
- 工作台直接编译共用的 `StepGroupView`、`ThreadEventView` 和文件产出卡。运行重试时保留每次产出的回执，同一事件的内容更新会刷新记录。Mac 用原生快速查看打开已验证的快照。

## 22. Mac 1.11.10 目标续跑

- 对照 iPadOS 1.8.70（391，`041f4d9c3`），目标卡在空闲时优先显示「继续目标」，并保留暂停操作。展开后可检查步骤、验收条件和证据。
- 符合恢复条件的目标继续使用原运行、模型、工作区和检查点。目标定义按原运行的持久化记录核对，运行按当前任务权限执行。目标预算和证据由共用运行时结算，同一轮只计一次。
- Mac 把当前待审批卡固定在输入区上方。审批按钮继续使用共用审批卡片，执行记录仍显示对应命令和审批结果。
- 计划确认消息在开始执行后按相同消息标识更新，执行归属通过共用分页状态刷新。

## 23. Mac 1.11.11 任务执行、浏览器和画布

| 用户流程 | Mac 实现与 iPad 复用 |
| --- | --- |
| 重开任务 | 共用运行记录、检查点和审批。已发出的模型请求可以在原运行续接。尚未派发的操作重新审批。已经派发且结果未知的操作留在「待核对」，可以从原任务发起只读核对。 |
| 目标和项目文件 | 目标续轮使用共用验收条件、真实回执和预算。在当前任务文件夹创建目录、写入、追加以及应用单文件补丁。摘要冲突会保留原文件。从草稿发布时校验草稿摘要，审批和结果保存到原任务。 |
| 任务检查器 | 浏览器和任务权限从任务旁边打开，返回时保留原会话和输入。标签栏和审批选择器由 iPad 和 Mac 编译同一份 SwiftUI 源码。窄窗用详情区承载检查器。 |
| 任务浏览器 | 保留任务菜单和消息链接入口。用户和 Agent 共用任务的 WebKit 页面与标签，交还控制时收起检查器。登录、付款和提交表单由用户接手。PDF 和图片使用共用下载服务，按批准的任务路径保存。 |
| 创意工作台 | 进入后先看画布库，选择或新建画布才打开编辑器。共用画布库条目、场景选择器、模板初始化和 `.floecanvas` 备份格式。Mac 可编辑文字、图片、视频和连线，保留锁定节点、分组、笔迹以及专业节点。专业节点的完整编辑在 iPad。 |
| 生成结果 | 从任务打开创意工作台后，可以把生成的图片和视频保存到原任务文件夹。也可以把结果加入目前选中的画布。 |

跨设备备份验证使用 iPadOS 1.8.71（392，`4278dbb11`）。原生导入入口接收了 Mac 编辑后的混合样例，保留编辑后的文字、两条连线、锁定分组、手绘笔迹以及原始图片和视频字节。

## 24. Mac 1.11.25 与 iPad 1.8.77（398）

iPad 参照提交为 `faa202ea3be60b188661bd55d1b10ac0f6eb3a94`，Mac 起点为已发布的 1.11.24（54）。对照沿正常入口查到持久化或工具回执。表中的项目描述源码路径，运行证据另见本节末尾。

| 操作 | iPad 398 | Mac 路径与差异 |
| --- | --- | --- |
| 新建、检索和重开任务 | iPad 的 `FloeAgentApp` 以任务为首列，支持不指定项目，按任务保留草稿、工作区和消息页。 | `MacWorkspaceRootView` 与 `HostAgentWorkspace` 提供新建任务、任务中心、按项目查看和会话分段读取。空白任务有独立目录，项目任务使用绑定的目录。Mac 额外提供系统菜单、快捷键和 Finder。 |
| 消息顺序、排队和引导 | `ThreadTimeline`、`ThreadComposerView` 和 `RunningInputModePolicy` 将已生效的引导记在用户时间线上，排队内容在执行前可以编辑。 | Mac 编译共用的时间线投影、卡片和运行输入规则。AppKit 输入框处理桌面大段粘贴、撤销和发送键。Mac 在任务头提供历史搜索，在原会话中重开保存的消息和运行记录。 |
| 聊天、计划、目标和临时聊天 | 用同一个输入区进入对应模式，计划确认发生在任务内，目标由模型按任务证据推进。临时会话在内存里，可以主动保留。 | `HostAgentWorkspaceView`、`MacTemporaryChat` 和 `FloeMacSelfRuntime` 接入共用模式、计划确认、目标续跑与临时会话上限。任务权限和定时任务自带弹窗。 |
| 工具发现、权限和审批 | 模式、工具设置和授权共同决定模型能调用什么；同一条运行记录保留申请、决定和结果。 | Mac 用自己的本机执行、屏幕录制和访问权限接点。工作区为默认边界，跨工作区按权限审批。设置里选择 Kimi CU 或 Floe，任务内的工具审批继续使用共用卡片。iOS 工作树在 398 之后对低风险内部工具的审批另有改动。 |
| 运行、子代理、文件产出和定时 | 任务检查器能查看进度、文件变更和产出，后台任务持久化并支持一次或重复运行。 | Mac 用共用运行记录和消息回执呈现终端、产出、子任务和进度。定时计划支持暂停、恢复和跳过下一次，手动运行打开对应任务。Mac 从任务中心显示错过的运行记录。 |
| 供应商、模型、视觉辅助和生图／生视频 | 供应商、模型列表、能力覆盖与辅助模型在设置里选择，图像和视频属于供应商模型能力。 | Mac 复用选择器、模型发现、能力目录、角色与模型配置。辅助视觉、原生本地模型和生成工具各按实际可用能力注册。iPad 的已保存模型能力变更批量审阅页还有差距。 |
| 附件和视觉证据 | `BrowserTaskSessionStore`、`image.inspect` 和共用视觉证据路由发送经过验证的图片和 PDF 页面。 | Mac 接通原生窗口截图、浏览器视口截图和 shell 声明输出的图片。运行回执、原始图像摘要、提供给模型的图像和聊天缩略图可逐级核对。Mac 的浏览器仍以语义元素点击为主，iPad 已有 OCR 文本点击和像素点击。 |
| 浏览器与远程操作 | 浏览器是任务的工具，用户接手时暂停 Agent；远程终端、VNC 和设备能力走各自授权。 | Mac 的 WebKit 浏览器从任务、检查器和对话链接进入。终端、VNC 与本机 Computer Use 各自验证权限和目标。浏览器截图保持在当前任务及当前标签，截图过程无须拉起前台窗口。 |
| 空间、附件和最近删除 | `SpaceRootView` 提供文件分类、批量选择和回收处理，工具箱从空间进入。 | Mac 的空间面向实际目录并保留工具箱，文件可用 Finder 和 Quick Look。可全选当前可见结果、一批移入废纸篓并批量撤销或恢复。系统限制读取废纸篓时从 Finder 找回。 |
| 创意和扩展工作区 | iPad 另有手记、Apple Pencil、复杂时间线、专业媒体和工程编辑器。 | Mac 提供画布、图片和视频工作台、结果回填和兼容的画布格式。iPad 手记完整工作流、专业编辑器及部分画布深层操作仍有差距。 |
| 设备同步、配置和更新 | 设备同步按设备选择会话与文件，iCloud 配置有独立授权。iPad 更新走 Apple 渠道。 | 设备会话和文件复用 `FloeDeviceSync`；Mac 有配置同步设置、合并的 Bridge 标签页和 Sparkle 自动检查更新。桌面与当前物理 iPad 的实际组合需要独立验收。 |

Mac 的工具发现走共用的 `tools.list`、`tools.search` 和运行时能力目录。实际可用项来自当前模型、任务模式及对应的 Mac 执行器。原生文件读写、输出发布、网络读取、图像与 PDF 阅读、OCR、子代理和工具结果回执已接入。iPad 的部分专用工具仍有差距，包括浏览器视觉坐标操作和原图导出、模型侧长驻交互 shell、以及高级媒体和工程工具。Mac 的文件管理菜单与模型的文件工具是两个不同入口。

浏览器截图从当前标签捕获实际视口，使用快速本机 OCR 生成文字和像素位置预览。需要更细的文字或快速识别未支持的语言时，可以对同一个截图调用 `image.ocr`。shell 通过 `captureImagePath` 声明任务文件夹内的输出图片。成功命令写入后生成独立截图留存，后续覆盖原文件不会改动已保存证据。

本机验收使用 Xcode 27.2（27B52）的 Apple 芯片 Mac Debug App。合成后台窗口、WebKit 页面和原生命令分别生成了截图。本机模型协议夹具解码并核对了三路像素，覆盖视觉主模型、纯文本主模型加辅助视觉、OCR 的像素位置、拒绝附带未更新或失败的截图以及重开回读。定时任务覆盖单次和重复跳过、暂停恢复、立即运行后打开任务、通知入口、上游完成后运行。工作台检查覆盖文件使用、模型弹窗、会话格式、消息顺序、历史搜索、临时聊天及审批。iPad 部分以 398 源码为本轮对照基线。

## 25. Mac 1.11.26 工作台界面验收

在固定 iPad 模拟器上运行 1.8.72（393）的隔离副本，在 Apple 芯片 Mac 上用 1.11.25（55）记录宽窗和窄窗，另对照 iPad 1.8.77（398）的发布源码。使用合成会话和独立工作区。

| 操作 | Mac 1.11.25 发现的问题 | Mac 1.11.26 的改动 |
| --- | --- | --- |
| 新建任务并选择模式 | 空白页占用了完整消息滚动区，模型配置按钮在欢迎语下方。模式名称与 iPad 不一致。 | 空白页按 398 的可用高度裁减，已有任务空状态使用 iPad 文案。模型提示复用 iPad 横条，放在输入框上方。模式菜单沿用四种选择和原输入框。 |
| 查找任务或消息 | 任务名在侧栏里筛，搜正文需要另进入任务中心。 | 放大镜移到侧栏顶部。沿用 iPad 搜索结果组件和 SQLite 搜索。Command-Shift-F 打开弹窗，从结果进入精确消息。Command-F 保留当前页面查找。 |
| 配置模型并刷新目录 | 加供应商时才能刷目录，生图与视频入口在列表上方。 | 模型设置共享 iPad 的官方目录区，直接刷新并显示来源与数量。生图和视频模型选择各归其供应商分组。 |
| 在空间查找并运行工具 | Mac 只显示工具名，靠名称或分组筛选。 | 空间保留文件和工具箱标签。工具箱复用 iPad 的目录、快捷工具和说明，按用途也能搜索。只展示 Mac 可用的工具，使用原生窗口运行。 |

实际走查从新建任务打开模型配置，关闭弹窗后返回工作台，从侧栏及快捷键打开全局搜索，并切换目标模式。在空间搜索「科学计算」后进入计算器，输入 `2^8` 得到 `256` 和历史记录。截图复查同时发现并修正了 Mac 双语资源缺项、工具箱原生标题与分段控件重叠，以及搜索焦点问题。

Xcode 27.2（27B52）的 Mac Debug 56 通过九项定向工作台检查。搜索输入框获得焦点后，合成消息正文命中并定位原消息。Space 的菜单和分段控件都可打开工具箱。宽窗和窄窗的设置导航与输入区触控尺寸检查通过。目录刷新、已保存供应商的选择器、历史翻页、审批允许与拒绝也通过。实体 iPad 体验仍待单独验收。

## 26. Mac 1.11.34（64）与 iPad 1.8.101（422）

| 操作 | 两端共用 | Mac 行为 |
|---|---|---|
| 在长会话中阅读、切换、再返回 | 消息分页、时间线、消息定位和回到最新按钮 | 窗口保留最近十个阅读位置。返回旧位置时查询该消息附近的记录，原分页游标仍负责加载缺页。搜索指定的消息优先。 |
| 选模型后离开会话，回来继续 | 模型与供应商身份、恢复点事务、可迁移的工具结果 | 记住会话选择。对于有安全恢复点的失败、中断和已保存检查点的普通任务，点击继续才允许换模型。首次使用的模型和恢复点一起入库。审批按当下权限重算。冷启动时尚在审批或输出中的任务、目标续跑和自动恢复仍要求原模型。 |
| 上次操作结果不明 | 已派发工具的结果核对、运行和工作区归属检查 | 单独开启核对回合，保留之前的执行记录。不得自动重放结果不明的写入。 |
| 跳过一轮、暂停和恢复记忆、只记一条 | ConversationMemoryPolicy、会话数据库版本 70、主模型输出的记忆指令 | 核验完整会话归属，排除编辑器、清理任务和临时聊天。暂停后恢复只允许新用户文字参与记忆提取，防止回复引用旧内容。 |
| 阅读公式和长回复 | Markdown 解析与 SwiftMath 字体资源 | 行内公式使用 AppKit 文本附件，独立公式可横向滚动。公式不参与普通段落合并。链接继续交由工作台处理。 |

性能对照使用同一台 Mac、同一编译配置、独立合成数据库和本机模拟供应商。每轮先加载 602 条消息，运行两路独立回复，随后在已完成的两个会话间切换十二次。主线程探针每 16 毫秒唤醒，记录的是实际唤醒间隔。另测连续改选十个会话、恢复旧消息、草稿回读和 8 MiB 文本编辑。阅读位置用保存的消息 ID 和视图定位结果核验，未测逐像素偏移。对照依据为两端源码和 Mac 原生窗口，未在本轮重跑实体 iPad。

### 原生窗口性能

以下为两份同配置 Debug App 交替运行三轮后的中位数，单位为毫秒。基线使用 1.11.33 发布后的主线源码 `ac882b6ec`。测试没有使用真实用户历史或外部模型。

| 指标 | 基线 | 1.11.34 | 目标 |
|---|---:|---:|---:|
| 切换耗时中位数 | 110.80 | 89.69 | ≤ 80 |
| 切换期间主线程探针 P95 | 123.34 | 94.66 | ≤ 50 |
| 切换期间主线程最长间隔 | 126.77 | 98.35 | ≤ 100 |
| 流式回复期间主线程探针 P95 | 20.37 | 19.36 | ≤ 20 |
| 切回仍在输出的会话 | 121.92 | 33.07 | — |
| 粘贴约 900 KB 的多行内容 | 87.15 | 67.75 | — |

切换耗时和切换期间主线程 P95 仍高于目标。每轮工作台根视图读取从 60 次增加到 72 次，编辑阶段采样的内存峰值中位数从 346.8 MB 变为 348.7 MB。后续应优先减少切换时视图重建和长文本布局。

## 27. Mac 1.11.35（65）与 iPad 1.8.101（422）

### 工作台与资料

工作台合并加载期间的界面刷新。最近四个会话复用按消息、运行、事件和审批状态核对的展示结果。草稿和编辑器按会话隔离，总容量保持 32 MiB。长对话记录阅读行和偏移，搜索定位优先。上下文圆环独立观察当前运行，区分已上报的用量和实时估算。

在「设置 → 记忆」逐项选择项目和普通会话，临时会话不收录。Mac 和 iPad 共用索引存储、切片、检索、证据核验和遗忘逻辑。Mac 用原生目录授权和会话读取，索引只存本机。辅助摘要单独授权，候选按任务或项目进入待审核。memory.search 和 memory.sources.read 可用 allSources 请求跨范围访问，普通权限需人工审批，完全访问仍受来源选择和实时可读性限制。

使用 iPad 1.8.101 标签中的 Swift 组件作参照，在 Mac 上使用同一份中英文长消息和两个独立数据库，核对索引数量、命中 ID、版本、片段和非零偏移。关闭摘要时两边均无候选和新增记忆。Mac 另用合成模型验证证据筛选、确认、遗忘及重建。未运行实体 iPad、两端完整 App 对照或真实付费模型。

### 原生性能验收

同一台 Mac，基线为 1.11.34 发布后的主线 814873d8f。每版各三轮 Debug 窗口，取各轮指标中位数。后台重建另测一轮。使用合成历史 602 条、双路流式回复、每轮 12 次切换和 10 个会话连续改选。耗时单位为毫秒。

| 指标 | 1.11.34 | 1.11.35 | 同时重建索引 | 目标 |
|---|---:|---:|---:|---:|
| 会话切换中位数 | 93.53 | 69.44 | 80.26 | ≤ 80 |
| 切换期间主线程探针 P95 | 92.64 | 79.70 | 91.36 | ≤ 50 |
| 流式回复主线程探针 P95 | 22.53 | 24.61 | 26.81 | ≤ 20 |
| 切回生成中的会话 | 48.26 | 35.53 | 120.45 | ≤ 35 |
| 粘贴 900 KB 多行文字 | 88.18 | 93.38 | 88.39 | ≤ 60 |
| 8 MiB 草稿编辑中位数 | 3.76 | 3.14 | 2.97 | — |

切换中位数达标，其余四项仍有差距。切换阶段根视图读取从 72 次降至 48 次。编辑阶段峰值内存中位数从 356.9 MB 变为 354.2 MB，同时重建索引单轮为 437.5 MB。采样显示仍有 SwiftUI 窗口布局和文本测量开销。流式回切波动较大，三轮分别为 34.71、35.53、72.22 ms。流式主线程 P95 和粘贴延迟出现回退，后台重建时回切仍有长帧。后续应进一步隔离大草稿布局和后台重建负载。Debug 合成负载不能代表所有设备或 Release 性能。

使用 FLOE_SMOKE_SOURCE_INDEX=1 运行 FloeMac/Tests/verify_workbench_performance.py 可检查后台重建和检索。另验收本机来源授权、非普通会话排除、暂停、旧版本拒读、PDF、Office、文件移动、删除、撤权、数据库关闭重开和权限路由。任务恢复、引导、审批、待回答问题、目标、模型切换、草稿、附件与浏览器使用 Mac 原生 Debug App 和合成服务验证。

## 28. Mac 1.11.36（66）工作台性能

Mac 复用共享分页与消息视图。每条消息为惰性列表提供一个固定的子视图，避免重复创建屏外行。跟随最新消息时，正文增高和输入框伸缩沿用底部锚点。结构变化、用户滚动、搜索跳转及阅读位置恢复仍单独处理。短段落走轻量排版，长段落继续使用原有可选中文本缓存。大段粘贴使用一个文本存储编辑事务。

打开会话时并行读取任务状态、历史和当前流，按会话及选择代次核对结果。先处理待回答问题，再读取队列。Mac 后台索引使用后台优先级，切换或当前回复更新时在分页及分批处理之间短暂让出运行时间。每次等待最多 240 ms，撤权可取消等待。未改变会话格式、模型授权或草稿上限。

### 同机原生窗口

同一台 Mac 使用 Debug 1.11.35（65）与候选版，各跑三轮。每轮使用独立合成数据库、602 条历史、两路本机流式回复、12 次连续切换及 10 个会话快速改选。索引组另跑三轮，同时重建至少 600 项。每 16 ms 采样主线程实际唤醒间隔，下表为每轮指标的中位数，单位为毫秒。

| 指标 | 1.11.35 | 1.11.36 | 同时重建索引 | 目标 |
|---|---:|---:|---:|---:|
| 会话切换中位数 | 74.18 | 67.05 | 68.64 | ≤ 80 |
| 切换主线程 P95 | 80.56 | 54.92 | 54.30 | ≤ 50 |
| 流式主线程 P95 | 25.00 | 18.63 | 19.77 | ≤ 20 |
| 回到生成中会话 | 39.68 | 67.67 | 73.54 | ≤ 35 |
| 900 KB 多行中英文粘贴 | 89.46 | 21.06 | 20.14 | ≤ 60 |
| 8 MiB 草稿编辑中位数 | 3.43 | 3.10 | 3.11 | — |

三轮回切耗时分别为旧版 103.09、39.09、39.68，新版 67.67、65.24、110.22，同时重建 73.54、63.92、113.02。切换主线程 P95 在新版三轮为 71.97、50.36、54.92，同时重建为 73.21、46.14、54.30。超过目标的长帧仍集中在跨会话切换和重新挂载输入框、消息列表时。流式更新未丢失采样，草稿、双路回复、快速改选和旧消息定位检查均通过。记录的是合成负载下的原生窗口数据，未将其外推为所有设备或正式构建的耗时。

另一次取消快速加载提示的实验在索引组捕获到一次工作台级刷新，未采用。正式候选保留加载提示。组件回归通过 43 项，OTA 检查通过 12 项。原生回归覆盖多行粘贴、编辑与展开、并行草稿、附件、引导、审批、故障续跑、待答问题恢复及浏览器任务隔离。
