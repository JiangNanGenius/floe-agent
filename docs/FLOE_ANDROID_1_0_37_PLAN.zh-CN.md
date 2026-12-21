# Android 1.0.37（146）对齐方案

建议这一版优先让用户能在安卓上接续工作。项目清单变动后有草稿可看，电脑上的任务等审批时手机可以处理，网络中断或进程重启后能找回上次结果。先解决重复执行和成果丢失风险，再增加自动处理范围。

签名候选已完成组件回归、模拟器重点场景和本地增量重建，公开发行待确认。以下记录立项时的差距与验收标准，[当前结果](FLOE_ANDROID_IOS_DELTA_AUDIT.zh-CN.md#android-1037146候选对账)单独更新。

## 立项对照范围

截至 2026-12-21 本次核对，[Android 1.0.36（145）](https://github.com/JiangNanGenius/floe-agent/releases/tag/android/v1.0.36) 源码为 `8a8a238fe`，之后 Android 路径仅更新了发行清单。GitHub 公开 Latest 为 iPadOS 1.9.8（436，`818e9c024`），[1.9.9（437）说明](./releases/notes/RELEASE_NOTES_1.9.9_BUILD_437.md)及源码已合入主线 `13317834d`。本次以 437 规划，未判定其 TestFlight 可用性。

增量核对覆盖 App、AssistantKit、Sources、Tests 和 FloeDeviceLink 的 71 个变化文件，另复查了 430–436 的高频流程及 [145 验收记录](./FLOE_ANDROID_IOS_DELTA_AUDIT.zh-CN.md#android-1036145交付回读)。这是重点路径的源码与既有证据盘点，未重跑全部历史操作。编号沿用原台账，以下均为待实施或补验项目。

## 缺口和优先级

| 原编号与优先级 | 安卓现状 | 下一步与完成条件 |
|---|---|---|
| C01/C02 · P0 任务执行 | 已注册子任务。安卓 [Harness](../FloeAndroid/shared/Sources/FloeAgentRuntime/Harness.swift) 达并发上限会报错，已有恢复记录，缺 437 的排队和统一用量归集 | 超额子任务先进先出，排队可取消。只合并正在执行且完全相同的委派。父、子及收尾请求按请求身份各计一次。目标反复无进展可暂停和续跑，持续有输出的长任务继续执行 |
| G04/C07 · P0 文件成果 | [加入项目](../FloeAndroid/app/src/main/kotlin/com/floe/android/ProjectImportAction.kt)能防重名并打开文件。[原生导入](../FloeAndroid/shared/Sources/FloeAndroidCore/G04ImportOutput.swift)在提交后尽力记录来源，缺 437 的导入恢复记录 | 同一请求中断重试找回已导入文件，保留用户后续编辑。成功后可继续编辑、另存新副本或返回任务。改名、移动、换项目、撤权和同名替换分别校验 |
| C01/C06/C07 · P0 主动助理 Beta | 有本地项目、任务、通知和模型，没有 [437 的单文件跟进服务](../FloeAgent/FloeApp/Assistant/ProactiveAssistantCenter.swift)及活动页 | 默认关闭。选择本地项目中的一份 Markdown 或文本清单，发现新增待办。允许仅本次或仅该文件同类事项自动生成简报、报价。活动页可打开、停用、重试和重新计价，保留旧稿 |
| B01–B03/C08 · P0 远程任务 | [Kotlin 设备协议](../FloeAndroid/core/devicelink/src/main/kotlin/com/floe/android/core/devicelink/DeviceHistorySync.kt)已有历史、附件、工作区和撤权，缺实时任务操作 | 从「设置 → 设备同步 → 已配对 Mac」查看任务、详情和等待原因，审批、回答或取消问题、补充指令、停止。未授权、旧端、断线可分辨，断线后只重读。停止以 Mac 确认的最终状态为准 |
| C03/C06/C07 · P1 日程与会议 | [日历和待办](../FloeAndroid/app/src/main/kotlin/com/floe/android/host/calendar/C06CalendarHostController.kt)能分别编辑，[会议助手](../FloeAndroid/app/src/main/kotlin/com/floe/android/host/meetingassistant/MeetingAssistantPrompt.kt)能提取待办，缺 [逐条跟进](../FloeAgent/FloeApp/Space/Meetings/MeetingTodoSection.swift)与日程联动 | 会议待办经确认保存，可筛选、标记、提醒、返回来源。显示今日冲突与一小时空档，联动延后日历事件和 App 提醒。部分失败时只补未完成一步 |
| B01–B03/C07 · P1 报价交给 Mac | 已有配对，缺项目级草稿授权、提交和回执。已发布 Mac 1.11.40 有远程任务宿主，未见新版配对草稿宿主 | 从本地项目选择电脑，支持一次性交办、查询、取回和保存；自动跟进另行授权。先用 437 对端验收，依对端实际能力开放。兼容端未交付时本机草稿仍可用 |
| C04/C07 · P1 工程交付 | 已有四类交付、报告、比较和[快照恢复](../FloeAndroid/app/src/main/kotlin/com/floe/android/host/delivery/StudioDeliverySnapshotCodec.kt)。缺设计与交付一致性提示，PCB 模型引用完整性待验 | 标明与当前源一致、已过期或无法核对。核验 PCB 内嵌模型、缺件和跨版本恢复，保留原件。带快照恢复为独立副本，无快照只读报告和导出物 |
| B01–B03/C08 · 后续 路线资料 | [iPad 设备宿主](../FloeAgent/FloeApp/Settings/DeviceHistorySyncHost.swift)可按会话提供 `routePlanPage`，安卓同步层未见对应接收 | 另排路线归档、只读查看和交给地图应用。先保证遇到可选字段仍能读取旧会话，不将路线缺失算成文件同步失败 |

## 实施顺序

### 1. 先保证重试安全

- 对照 [437 执行测试](../FloeAgent/Tests/FloeAgentRuntimeTests/HarnessExecutionOptimizationTests.swift)选择性移植调度、请求用量和停滞判定，保留 Android 的运行时、授权、前后台切换与设备工具注册。普通命令、输入和写入不按参数相同自动跳过。执行结果不明时先核对回执，禁止盲目重发。
- 参考 [ProjectOutputJournal](../FloeAgent/Modules/FloeAssistantKit/Sources/FloeAssistantKit/ProjectOutputJournal.swift) 记录任务、项目根、成果、摘要、目标和文件身份。区分重试与用户明确另存。文件已提交但索引未完成时修复来源索引，不能把用户改过的文件改回去。
- 沿用运行中 Linux 工作区和 7 天回收站。补验本机草稿、Linux 写入和设备拉取相遇时的冲突、两个项目并行、满盘、中断、同名恢复与自定义期限。先保留可恢复版本，再传播删除。

### 2. 接入本机主动助理和远程任务

两条实现可并行，分别负责本地项目和设备协议。设置、导航、数据库迁移及原生打包统一集成。

- **本机助理**　设置只放开关、模型、限额和跟进规则。首页有活动才显示摘要，点开看待处理、进行中、草稿和失败原因。手机用单页与二级弹窗，平板沿用双列。活动不挤占主侧栏。
- **复用范围**　先验证 [FloeAssistantKit](../FloeAgent/Modules/FloeAssistantKit/Package.swift) 中清单、报价、状态转换和 GRDB 存储能否在 Android Swift 目标编译。处理 CryptoKit 与文件身份差异，沿用 Android 已有摘要实现及数据库迁移入口。Kotlin 负责界面、服务、通知与系统授权。Apple 界面和日历适配层不移植。
- **自动处理范围**　只看明确选择的本地文件，沿用 437 的 256 KiB 上限，排除隐藏目录、凭据、挂载和生成稿。文件变化合并处理，重启补查，后台受限时显示最近检查时间。资料内容无权扩大授权。未选模型、超限、模型变化、源文件变化或输出截断均不得保存为完成。金额用十进制重算，缺价标待确认，不代发报价。
- **远程任务**　复用 [FloeDeviceLink](../FloeDeviceLink/README.md) 认证链路和 v1 可选能力。区分未支持、未授权和可用。列表按页，详情可见时才刷新。操作带唯一编号及对应任务、运行、审批或问题修订。切换设备、撤权、断开配对立即隔离旧结果。远程任务权限、会话共享、文件共享、报价跟进分别管理。

### 3. 把结果带回原工作

- 会议和日程复用现有待办及提醒。读取日历不触发写权限；写入时再按需申请。空档在本机计算，日程正文不自动发给模型。联动修改记录各自的系统回执，日历已改而提醒失败时能单独修复。
- [Mac 草稿接续](../FloeAgent/FloeApp/Assistant/PairedDraftTransport.swift) 使用既有 `projectDraft` 操作。一次性交办独立于自动跟进开关。按设备、项目和授权代次保存进度，离线关闭后保留待撤回记录，重连先处理撤回。切换电脑不能转发旧请求。旧端不支持时明确说明，保留本机处理。
- 工程处理继续以 Android 原生应用和任务 Linux 为主。通用格式由 Agent 经 `exec.shell` 自主选择工具并交付可重开的成果。三维参数合并、重型原生编辑留在具备工程语义的端。安卓不把普通文件复制显示成设计合并。

### 4. 集中验收与发行准备

先把入口、后端、失败恢复接齐。每批只做阻塞性编译与针对性测试，然后串行构建 ARM64 和一份 Full 候选。复用未改变的既有证据，修复后只回归受影响场景。

| 场景 | 通过凭据 |
|---|---|
| 多任务与续跑 | 并发上限外再提交两项，取消一项，剩余项按序完成。重放分段用量不重复累计，长任务持续输出不误停 |
| 项目闭环 | 同一成果导入后编辑、杀进程再重试，仍只有一个保留编辑的文件。主动另存得到第二份。删除恢复、跨端冲突和满盘失败均保留原数据 |
| 主动助理 | 清单新增两项，只处理明确选择的范围。重复扫描不重生成，修改数量重算成独立新稿。关闭、撤权、重启后无多余模型调用 |
| 手机接管 Mac | 用旧端、未授权端和兼容端各走一次。模拟审批回执丢失、问题更新和停止中断，重连后核对实际结果。报价用独立项目授权验收 |
| 会议与交付 | 会议待办回到原文，日程改期可恢复半完成状态。用真实导出格式测含模型、缺模型、过期和无快照四类样本 |
| 升级 | 从 145 走增量，较老版本直下完整包；断网或损坏时回退、切换镜像、取消后继续，核对安装器和数据保留。区分应用内下载与 ADB 覆盖安装 |

主验沿用 ARM64 模拟器、窄屏和平板布局及 Swift/Mac 对端。三星有条件时补厂商后台、日历、输入法及存储授权。供应商真实调用与合成响应分别记录。后续只分发 Full APK，保留签名、摘要、16 KiB 和公开回读检查。验收与正式发布分开记录。
