<!-- docs-updated: 2026-12-24 -->
# 当前版本与验证状态 / Current release and verification status

这是带核实日期的渠道快照。各渠道独立更新；源码版本、公开下载、Apple 审核与测试组可用性分别核对。 / This is a dated channel snapshot. Source versions, public downloads, Apple review and beta-group availability are separate states.

## 2026-12-24 iOS TestFlight 1.9.17

[Floe Agent 1.9.17（445）](releases/builds/FLOE_1.9.17_BUILD445_DELIVERY.md) 已向内部 Floe QA 开放，publictest1 外测已提交，回读为 `WAITING_FOR_BETA_REVIEW`。本次只交付 TestFlight，实际 iCloud 双端同步待验证。正式发布保持暂停。 / Build 445 is available to Floe QA. The publictest1 review submission returned `WAITING_FOR_BETA_REVIEW`. No App Store submission was made for 445.

## 2026-12-24 iOS TestFlight 1.9.16

[Floe Agent 1.9.16（444）](releases/builds/FLOE_1.9.16_BUILD444_DELIVERY.md) 已向内部 Floe QA 开放，publictest1 外测已提交，回读为 `WAITING_FOR_BETA_REVIEW`。本次只交付 TestFlight。 / Build 444 is available to Floe QA. The publictest1 review submission returned `WAITING_FOR_BETA_REVIEW`. No App Store submission was made for 444.

## 2026-12-24 iOS App Store 与 TestFlight

[Floe Agent 1.9.15（443）](releases/builds/FLOE_1.9.15_BUILD443_DELIVERY.md) 已向 Floe QA 开放。publictest1 外测提交后为 `WAITING_FOR_BETA_REVIEW`，App Store 送审后为 `WAITING_FOR_REVIEW`。 / Build 443 is available to Floe QA. External beta and App Store reviews were submitted separately.

## 2026-12-24 iOS TestFlight

[Floe Agent 1.9.14（442）](releases/builds/FLOE_1.9.14_BUILD442_DELIVERY.md) 已向内部 Floe QA 开放，已提交 publictest1 外测审核（`WAITING_FOR_BETA_REVIEW`）。 / Build 442 is available to the internal Floe QA group. External review for publictest1 is pending.

## 2026-12-23 iOS TestFlight

[Floe Agent 1.9.13（441）](releases/builds/FLOE_1.9.13_BUILD441_DELIVERY.md) 已向内部 Floe QA 开放，publictest1 正在等待 Apple 外测审核。 / Build 441 is available to Floe QA and awaiting external beta review for publictest1.

[Floe Agent 1.9.12（440）](releases/builds/FLOE_1.9.12_BUILD440_DELIVERY.md) 已向内部 Floe QA 开放，外测未送审。 / Build 440 is available to Floe QA. External beta review has not been requested.

## 2026-12-16 安装包与指南 / Downloads and guides

以下为已核对的 GitHub 发布文件。首次安装时按平台选包。 / These files were checked on GitHub. Choose the installer for your platform.

| 平台 / Platform | 首次安装 / First install | 教程 / Tutorials |
| --- | --- | --- |
| iPhone / iPad | [1.9.7 · 435](https://github.com/JiangNanGenius/floe-agent/releases/tag/v1.9.7) · IPA 需自行签名 / Sign the IPA yourself | [中文](IOS_RECIPES.zh-CN.md) · [English](IOS_RECIPES.md) |
| Mac | [1.11.35 · DMG](https://github.com/JiangNanGenius/floe-agent/releases/tag/floe-mac-v1.11.35) · Apple silicon, macOS 15+ | [中文](MAC_GUIDE.zh-CN.md) · [English](MAC_GUIDE.md) |
| Android | [1.0.32 · Full APK](https://github.com/JiangNanGenius/floe-agent/releases/tag/android/v1.0.32) · ARM64, Android 9+ | [中文](ANDROID_GUIDE.zh-CN.md) · [English](ANDROID_GUIDE.md) |

2026-12-20 03:48 UTC 核实，1.9.7（435）已在 Floe QA 可安装，publictest1 等待 Apple 外测审核（`WAITING_FOR_BETA_REVIEW`）。实际下载的 IPA 与 GitHub 和 Feather 一致。 / Floe QA can install 1.9.7 (435). External beta review is pending. The downloaded IPA matches GitHub and the live Feather feed. [435 交付记录 / Delivery](releases/builds/FLOE_1.9.7_BUILD435_DELIVERY.md)

## 2026-12-13 TestFlight 快照（421） / TestFlight snapshot (421)

2026-12-13（UTC）核实，Floe QA 可通过内部 TestFlight 安装 1.8.100（421）。 / Apple confirmed Floe QA availability for 1.8.100 (421). [421 交付记录 / Delivery](releases/builds/FLOE_1.8.100_BUILD421_DELIVERY.md)

421 已加入现有 `publictest1`。已提交外测审核，尚未确认公开可安装。 / Build 421 is attached to publictest1. Submitted for beta review. Public availability is pending. [Apple 回读 / Readback](https://github.com/JiangNanGenius/floe-agent/actions/runs/49068772045)

## 2026-12-10 TestFlight 快照（417） / TestFlight snapshot (417)

2026-12-10（UTC）核实，内部 TestFlight 的 Floe QA 可安装 1.8.96（417）。本版支持从设置直接启动共享 Linux，改进慢启动等待与任务接续。 / On December 10, 2026 (UTC), Floe QA availability was verified for 1.8.96 (417). This build adds shared Linux startup from Settings and improves slow startup and task recovery. [417 交付记录 / Delivery](releases/builds/FLOE_1.8.96_BUILD417_DELIVERY.md)

417 已加入现有 `publictest1` 并提交 Beta 审核，Apple 状态为「等待 Beta 审核」，审核通过后的自动通知已启用。 / Build 417 is attached to publictest1 and awaiting external TestFlight review. Automatic notification is enabled. [Apple 状态 / Apple readback](https://github.com/JiangNanGenius/floe-agent/actions/runs/48582870702)

## 2026-12-10 TestFlight 快照 / TestFlight snapshot

2026-12-10（UTC）核实，内部 TestFlight 的 Floe QA 可安装 1.8.95（416）。本版改进 Linux 启动诊断、恢复及 SSH 连接。 / On December 10, 2026 (UTC), Floe QA availability was verified for 1.8.95 (416). The build improves Linux startup diagnostics, recovery, and SSH connections. [416 交付记录 / Delivery](releases/builds/FLOE_1.8.95_BUILD416_DELIVERY.md)

416 已加入现有 `publictest1` 并提交 Beta 审核，Apple 状态为「等待 Beta 审核」，已启用审核通过后的自动通知。 / Build 416 is attached to publictest1 and awaiting external TestFlight review. Automatic notification is enabled. [Apple 状态 / Apple readback](https://github.com/JiangNanGenius/floe-agent/actions/runs/48475468689)

## 2026-12-06 TestFlight 快照 / TestFlight snapshot

2026-12-06 核实，内部 TestFlight 的 Floe QA 可安装 1.8.94（415）。本版新增 Google Vertex AI Search 和 Jina Search。 / On December 6, 2026, Floe QA availability was verified for 1.8.94 (415). The build adds Google Vertex AI Search and Jina Search. [415 交付记录 / Delivery](releases/builds/FLOE_1.8.94_BUILD415_DELIVERY.md)

415 已加入公开测试组 `publictest1`。2026-12-06 读回为「等待 Beta 审核」，通过后自动通知。 / Build 415 is attached to publictest1 and awaiting external TestFlight review. Automatic notification was verified. [公开测试 / Public beta](https://testflight.apple.com/join/nz6qeT2J)

## 其他渠道 / Other channels

GitHub 稳定最新版和在线 Feather 源均已核对至 **1.8.100（421）**。 / GitHub Latest and the live Feather feed point to the verified unsigned IPA for **1.8.100 (421)**. [GitHub Release](https://github.com/JiangNanGenius/floe-agent/releases/tag/v1.8.100) · [发布回读 / Publication readback](https://github.com/JiangNanGenius/floe-agent/actions/runs/49067897774) · [补发记录 / Backfill](releases/repairs/FLOE_GITHUB_RELEASE_BACKFILL_20261210.md)

1.8.72（393）于 2026-11-23 带新版 iPad 宣传图重新提交 App Store 正式审核，当日回读为「等待审核」，设置为审核通过后自动发布。 / Build 393 was submitted again on 2026-11-23 with the updated iPad screenshot. Apple reported Waiting for Review that day, with automatic release after approval. [审核记录 / Review](releases/builds/FLOE_1.8.72_BUILD393_DELIVERY.md#app-store-正式审核)

## 2026-11-19 iOS 1.8.45（366）

Floe QA 已可安装，publictest1 已送审。此版加入首次启动协议并改进游戏助手和 RPG Maker MV 运行准备。协议流程通过 iPad 模拟器聚焦验证。 / Floe QA can install this build and public beta is awaiting review. This build adds the first-launch agreement and improves the game assistant and RPG Maker MV runtime preparation. The agreement flow passed focused iPad Simulator validation. [366 交付记录 / Delivery](releases/builds/FLOE_1.8.45_BUILD366_DELIVERY.md)

## 2026-11-18 iOS 1.8.43（364）

Floe QA 已可安装 364；publictest1 为 `WAITING_FOR_BETA_REVIEW`。GitHub stable/latest、完整安装包检查及在线 Feather 源均通过。353 的正式版关联和发布设置未改动。 / Floe QA can install 364; public beta review is pending. Stable/latest publication, full IPA verification and live Feather readback passed. The formal build 353 bindings and settings were preserved. [364 交付记录 / Delivery](releases/builds/FLOE_1.8.43_BUILD364_DELIVERY.md)

本版改进游戏助手的标准工作区／Git 工具、目录选择和试玩前刷新。完整本地设备构建及签名核验通过；多引擎真实试玩仍未全部覆盖。 / This build improves workspace/Git tools, game folder selection and pre-play refresh. Local device build and signing checks passed; complete multi-engine gameplay remains unverified.

## 2026-11-16 iOS 内部测试 / Internal TestFlight

Floe QA 已可安装 1.8.36（357）。本版优化模型流和长任务消息处理，修复打印结果状态并缩小安装包。 / Floe QA can install build 357, with streaming and long-task improvements, a print-result fix and a smaller package. [357 交付记录 / Delivery](releases/builds/FLOE_1.8.36_BUILD357_DELIVERY.md)

Floe QA 已可安装 1.8.35（356）。本版加入原生分子三维预览，并带入建筑、游戏、聊天、串口与编辑工具改进。 / Floe QA can install build 356. It adds native 3D molecule previews and updates building, game, chat, serial and editing tools. [356 交付记录 / Delivery](releases/builds/FLOE_1.8.35_BUILD356_DELIVERY.md)

## 2026-11-15 iOS 内部测试 / Internal TestFlight

Floe QA 已可安装 1.8.33（354）。Linux 终端可离线安装加速工具，图片工作台可用 Apple Pencil 在画布上直接操作。 / Floe QA can install build 354. The Linux terminal can install acceleration tools offline, and the image workbench supports direct Apple Pencil editing. [354 交付记录 / Delivery](releases/builds/FLOE_1.8.33_BUILD354_DELIVERY.md)

Floe QA 已可安装 1.8.32（353）。打开空仓库时的错误弹窗已修复，源码管理按钮已在 iPad mini 模拟器上核对。 / Floe QA can install build 353. Source Control now opens an uninitialized workspace without an error alert. The updated sidebar controls were verified on the iPad mini simulator. [353 交付记录 / Delivery](releases/builds/FLOE_1.8.32_BUILD353_DELIVERY.md)

Floe QA 已可安装 1.8.31（352）。共享 Linux 可在启动前或「设置 → 执行环境」中升级。iPad 模拟器从旧磁盘升级后，原终端重新连接，虚拟屏幕显示了新系统的终端。云端语音输入在两次模拟断线后恢复，最终文字仅提交一次。 / Floe QA can install build 352. The iPad Simulator upgraded an existing Linux environment, reconnected its terminal and displayed the new guest’s console. Cloud dictation recovered across two forced disconnects and committed the final transcript once. [352 交付记录 / Delivery](releases/builds/FLOE_1.8.31_BUILD352_DELIVERY.md)

Floe QA 已可安装 1.8.30（351）。此构建整理旧 Linux 镜像、改进换机后容量估算，并在 GPU 初始化失败时保持 Linux 可启动。用户已在此前出现容量异常的换机 iPad 上确认清理完成。 / The internal build retires old Linux disks, improves storage estimates after migration and starts Linux on the CPU if GPU initialization fails. The user confirmed that cleanup completed on the migrated iPad that had shown excessive storage use. [交付记录 / Delivery](releases/builds/FLOE_1.8.30_BUILD351_DELIVERY.md)

Floe QA 已可安装 1.8.29（350）。本版修复换机后的磁盘整理启动失败，并调整工具箱助手的终端绑定和退出行为。该 iPad 更新后的实际释放量待核对。 / The build is installable by the internal Floe QA group. Actual free-space recovery on the migrated iPad is pending. [交付记录 / Delivery](releases/builds/FLOE_1.8.29_BUILD350_DELIVERY.md)

## 2026-11-14 iOS 内部 TestFlight

Floe QA 已可安装 348，签名成品与本地构建匹配。设置中的 Linux 清理目录复用和旧磁盘整理接续已进入内部测试，iPad 的实际容量变化待实测。[348 交付记录](releases/builds/FLOE_1.8.27_BUILD348_DELIVERY.md)

## 2026-11-14 iOS 1.8.25（346）渠道核对 / iOS delivery snapshot

| 渠道 / Channel | 已核实结果 / Observed result |
| --- | --- |
| 内部TestFlight / Internal TestFlight | [签名及内部分发](https://github.com/JiangNanGenius/floe-agent/actions/runs/43575682995)成功；另经独立Apple GET确认VALID／未过期／Floe QA IN_BETA_TESTING。 / Signing/upload succeeded; independent GET confirmed internal availability. |
| GitHub／Feather | [v1.8.25 stable/latest](https://github.com/JiangNanGenius/floe-agent/releases/tag/v1.8.25)的实际unsigned IPA及在线源严格匹配；[正常发布与awaited Feather](https://github.com/JiangNanGenius/floe-agent/actions/runs/43577549220)通过。 / Actual unsigned IPA and live feed verified; your own signing is required. |
| 公开TestFlight／正式App Store / Public TestFlight and App Store | 本轮均未提交。 / Neither submitted this round. |

本机正式归档925.43秒和严格封包通过，App与全部19份符号已保存；14项字体App方法和78项工具策略宿主方法复用既有通过证据。手动字体页面、换机容量整理、真实Linux客户机清理及跨设备Keychain仍待验，不计历史回收为本版收益。 / The full local archive/package passed; the App and all 19 symbol bundles were retained. Existing 14 font App tests and 78 tool-policy host tests were reused. Manual font UI, physical storage recovery, real guest cleanup and cross-device Keychain arrival remain unverified.

## 2026-11-14 iOS 1.8.24（345）渠道与设备核对 / iOS delivery and device snapshot

| 渠道 / Channel | 已核实结果 / Observed result |
| --- | --- |
| 内部TestFlight / Internal TestFlight | [独立Apple GET](https://github.com/JiangNanGenius/floe-agent/actions/runs/43541088705)确认VALID、未过期、Floe QA为IN_BETA_TESTING；M4实际安装345。 / Internal availability and actual M4 installation confirmed. |
| GitHub／Feather | [v1.8.24 stable/latest](https://github.com/JiangNanGenius/floe-agent/releases/tag/v1.8.24)实际unsigned IPA及在线更新源严格匹配；[正常发布及awaited Feather](https://github.com/JiangNanGenius/floe-agent/actions/runs/43541546475)通过。 / Exact unsigned IPA and live-feed readback passed; your own signing is required. |
| 公开TestFlight／正式App Store / Public TestFlight and App Store | 本线程均未提交。 / Neither submitted by this thread. |

4项生产组件和63项定向App方法实际通过，完整iOS归档及严格封装通过。raw App ZIP较343减少268,554,477字节；这是软件包变化，不是用户数据回收。设备UI仍显示343旧blocked回执，未开始新的345整理；真实Linux客户机清理及跨设备Keychain到达也待验。屏幕共享与键盘捕获已关闭，iPad归还用户。 / Four focused production-component tests,63 App tests and the full device archive/package passed. The raw App ZIP is268,554,477 bytes smaller. This is package reduction, not reclaimed user data. Device storage optimization, real guest cleanup and cross-device Keychain arrival remain unaccepted; remote control has been released.

## 2026-11-14 iOS 1.8.22（343）渠道与真机核对 / iOS delivery and device snapshot

| 渠道 / Channel | 已核实结果 / Observed result |
| --- | --- |
| 内部TestFlight / Internal TestFlight | [独立Apple GET](https://github.com/JiangNanGenius/floe-agent/actions/runs/43483085373)确认VALID、未过期、Floe QA为IN_BETA_TESTING；M4通过TestFlight更新，CoreDevice独立确认为1.8.22（343）。 / Internal availability and actual M4 installation confirmed. |
| GitHub／Feather | [v1.8.22 stable/latest](https://github.com/JiangNanGenius/floe-agent/releases/tag/v1.8.22)的实际unsigned IPA和在线当前／旧客户端条目严格匹配；[正常发布及awaited Feather](https://github.com/JiangNanGenius/floe-agent/actions/runs/43483448749)成功。 / Exact unsigned IPA and both live-feed heads verified; your own signing is required. |
| 公开TestFlight／正式App Store / Public TestFlight and App Store | 均未提交。 / Neither submitted. |

实际Darwin生产组件编译／链接及6项定向方法通过、跳过0；完整iOS归档980.37秒及严格封装通过，App与19份符号已保全。343真机启动为registered，两批历史与两项未完作业被接续；一次手动整理仍返回source-preserving-abort-source-ctime、blocked／recovery-pending，尝试0项、文件分配减少0。208.31GB是整理前文件分配估算，AFC系统剩余空间也未见新增收益。两份原盘及精确暂存副本仍在，未复制盘体；屏幕共享和键盘捕获已关闭。后续继续用旧完整内容摘要核实恢复，不改343冻结产物。 / Six focused production-component tests and the complete device archive/package passed. On-device bootstrap succeeds, but actual recovery is blocked by the original source-ctime check. The estimate is not reclaimed space; original disks remain and remote control has been released. Follow-up recovery work does not change the immutable343 source or artifact.

## 2026-11-14 iOS 1.8.21（342）渠道核对 / iOS delivery snapshot

悉尼01:52独立确认内部可安装，01:59完成正常安装包及在线更新源严格读回。 / Internal availability was independently confirmed at01:52 Sydney time; actual installer and live-feed readback completed at01:59.

| 渠道 / Channel | 已核实结果 / Observed result |
| --- | --- |
| 内部TestFlight / Internal TestFlight | [独立Apple GET](https://github.com/JiangNanGenius/floe-agent/actions/runs/43446740414)确认VALID、未过期、Floe QA为IN_BETA_TESTING。 / Independently verified as available internally. |
| GitHub／Feather | [v1.8.21 stable/latest](https://github.com/JiangNanGenius/floe-agent/releases/tag/v1.8.21)实际unsigned IPA及在线源严格匹配；[正常发布及awaited Feather](https://github.com/JiangNanGenius/floe-agent/actions/runs/43446995796)成功。 / Actual unsigned IPA and live-feed readback passed; your signing is required. |
| 公开TestFlight／正式App Store / Public TestFlight and App Store | 均未提交，315及331安排保持。 / Neither submitted; existing arrangements remain unchanged. |

本次修旧磁盘整理作业在原盘未更换时的安全收尾，保留原盘、旧摘要、资料和软件。实际Darwin组件8方法与完整iOS归档、规范封装通过，App及19份符号已保存。342已在M4实测：启动时对旧关闭回执的识别失败，按钮未产生新整理作业；208.22GB为界面文件分配估算，本次新增回收0。13份恢复盘、资料和软件保留，此前338约124.85GB收益不重复计算。 / This narrow repair preserves original data. Eight real Darwin-component tests and the complete iOS archive/package passed. On the M4, build342 fails to register optimization because retained closure receipts are rejected. No new job starts or storage is reclaimed; 208.22GB is a file-allocation estimate. All recovery disks and data remain, and the earlier124.85GB gain is not counted again.

## 2026-11-13 iOS 1.8.20（341）渠道核对 / iOS delivery snapshot

| 渠道 / Channel | 已核实结果 / Observed result |
| --- | --- |
| 内部TestFlight / Internal TestFlight | [独立Apple GET](https://github.com/JiangNanGenius/floe-agent/actions/runs/43415971013)确认VALID、未过期、Floe QA为IN_BETA_TESTING；M4实际更新到341。 / Independent GET and actual M4 installation confirmed. |
| GitHub／Feather | [v1.8.20 stable/latest](https://github.com/JiangNanGenius/floe-agent/releases/tag/v1.8.20)的实际未签名IPA、来源及实时源严格匹配；[正常发布及awaited Feather](https://github.com/JiangNanGenius/floe-agent/actions/runs/43416301156)通过。 / Strict artifact/source and live-feed readback passed; the unsigned IPA requires your own signing. |
| 公开TestFlight／正式App Store / Public TestFlight and App Store | 均未提交，315与331安排保持。 / Neither submitted; existing arrangements remain unchanged. |

341有31项相关实际方法通过，但M4容量验收未通过：本次唯一一次整理被blocked／recovery-pending阻断，优化0项、文件分配减少0；整理前208.14GB为App估算，不是净可回收量。原盘、资料和软件保留，338此前约124.85GB收益不重复计算。iPad已交还，屏幕共享和键盘捕获已关闭。Goal／素材完整设备交互、物理语音及ASR仍未验收。 / The 31 focused method passes do not establish physical storage recovery. The single M4 optimization was blocked with zero files optimized and zero allocation reduction. The 208.14GB figure was an estimate. Original data remains; the iPad has been returned and remote control stopped. Full Goal/material interactions and physical voice/ASR remain unverified.

## 2026-11-13 iOS 1.8.19（340）渠道核对 / iOS delivery snapshot

| 渠道 / Channel | 已核实结果 / Observed result |
| --- | --- |
| 内部TestFlight / Internal TestFlight | [独立Apple GET](https://github.com/JiangNanGenius/floe-agent/actions/runs/43371052587)确认VALID、未过期、Floe QA可安装；M4单App查询为340。 / Independent GET and actual installation confirmed. |
| GitHub／Feather | [v1.8.19 stable/latest](https://github.com/JiangNanGenius/floe-agent/releases/tag/v1.8.19)、实际IPA与实时源均严格匹配；[正常发布及awaited Feather](https://github.com/JiangNanGenius/floe-agent/actions/runs/43371202738)通过。 / Exact unsigned IPA/source verified; your signing is required. |
| 公开TestFlight／正式App Store / Public TestFlight and App Store | 均未提交，315与331安排保持。 / Neither submitted. |

容量真机仍未完成：340维护入口暂不可用，面板0／2／11是339遗留快照；当前观察到两批未完成历史，还需统一恢复。另识别13盘以外的6份旧迁移盘，准备无损整理；不能把分配量相加当净回收。13盘／资料保留，不重复计算338已回收的124.85GB。用户复测录音已有改善，素材入口与连续回放按新指令和磁盘并行准备下一修复版。 / Physical recovery remains incomplete; old histories and six migration disks need follow-up. No new reclaim is claimed; recording improvements proceed in parallel.

## 2026-11-13 iOS 1.8.18（339）渠道核对 / iOS delivery snapshot

悉尼时间14:33独立确认内部可安装，14:41完成正常安装包和实时Feather读回。 / Internal availability was independently confirmed at14:33 Sydney time; installer and live-feed readback completed at14:41.

| 渠道 / Channel | 已核实结果 / Observed result | 来源与边界 / Source and limits |
| --- | --- | --- |
| 内部TestFlight / Internal TestFlight | Apple `VALID`、未过期，Floe QA `IN_BETA_TESTING` | [独立Apple GET](https://github.com/JiangNanGenius/floe-agent/actions/runs/43359648620)成功；M4单App独立查询与真实界面均为339。 / Independent GET and actual M4 installation confirmed. |
| GitHub／Feather | [v1.8.18 stable/latest](https://github.com/JiangNanGenius/floe-agent/releases/tag/v1.8.18)及实时安装源严格读回通过 | [正常发布及awaited Feather](https://github.com/JiangNanGenius/floe-agent/actions/runs/43359937203)成功，实际IPA及来源匹配。 / Actual unsigned IPA and source matched; your signing is required. |
| 公开TestFlight／正式App Store / Public TestFlight and App Store | 339未提交 / Not submitted | 315正式版与331撤回安排保持。 / Existing formal and withdrawn-public arrangements remain unchanged. |

M4同一历史回执仅有两个真实文件快捷入口，TXT／HTML原生阅读完整2/2与8/8行；内部diff元数据误入文件路径已修。容量仍部分完成：此前实际回收124.85GB，本次没有重复计入；安装改变App数据目录地址，新空authority目录没有接续旧恢复记录，继续下一窄修。13份旧恢复盘和已有资料均保留。 / The same saved receipts now show only two real file shortcuts, with complete native TXT/HTML reading. Storage recovery remains incomplete: installation changed the data-container path and left the old recovery history behind. The next narrow repair addresses this; the earlier124.85GB gain is not counted again.

## 2026-11-13 iOS 1.8.17（338）渠道核对 / iOS delivery snapshot

悉尼时间11:24独立确认内部可安装，11:32完成正常安装包与实时Feather源读回。 / Internal availability was independently confirmed at11:24 Sydney time; installer and live-feed readback completed at11:32.

| 渠道 / Channel | 已核实结果 / Observed result | 来源与边界 / Source and limits |
| --- | --- | --- |
| 内部TestFlight / Internal TestFlight | Apple `VALID`、未过期，Floe QA `IN_BETA_TESTING` | [独立Apple GET](https://github.com/JiangNanGenius/floe-agent/actions/runs/43336682006)成功；M4已实际通过TestFlight安装338。 / Available internally and actually installed on the supplied M4. |
| GitHub／Feather | [v1.8.17 stable/latest](https://github.com/JiangNanGenius/floe-agent/releases/tag/v1.8.17)及实时安装源严格读回通过 | [正常发布及awaited Feather](https://github.com/JiangNanGenius/floe-agent/actions/runs/43336958821)成功，实际IPA大小、摘要及来源一致。 / Actual IPA size, digest and source matched; your signing is required. |
| 公开TestFlight／正式App Store / Public TestFlight and App Store | 338未提交 / Not submitted | 315正式版、331撤回及未变更的旧渠道安排保持。 / Existing formal and withdrawn-public arrangements remain unchanged. |

M4的69秒旧录音回放／暂停／拖动／±15秒、新原生TXT和HTML完整阅读已通过。无损整理实际增加124,848,209,920B设备可用空间，但13份中8完成，第9项进入恢复保护，后4未处理；重点文件栏误读内部diff描述也已复现。339继续定向修补，不能将338写成所有设备问题通过。 / Saved-recording playback and complete native TXT/HTML reading passed. Storage reclaimed124.85GB, but recovery is partial;339 addresses the remaining recovery and shortcut-parsing defects. Live microphone and cloud speaker quality remain unverified.

## 2026-11-13 iOS 1.8.16（337）渠道核对 / iOS delivery snapshot

悉尼时间06:26内部读回，06:33完成安装包与实时更新源读回。 / Internal availability was checked at06:26 Sydney time; installer and live-feed readback completed at06:33.

| 渠道 / Channel | 已核实结果 / Observed result | 来源与边界 / Source and limits |
| --- | --- | --- |
| 内部TestFlight / Internal TestFlight | Apple `VALID`、未过期，Floe QA `IN_BETA_TESTING` | [独立Apple GET](https://github.com/JiangNanGenius/floe-agent/actions/runs/43290081138)成功；内部组可安装。 / Independently verified and available to the existing internal group. |
| GitHub／Feather | [v1.8.16 stable/latest](https://github.com/JiangNanGenius/floe-agent/releases/tag/v1.8.16)及实时安装源严格读回通过 | [正常发布及awaited Feather](https://github.com/JiangNanGenius/floe-agent/actions/runs/43290272502)成功，实际IPA大小、摘要及来源一致；未签名包需自行签名。 / Publication and awaited feed passed; actual IPA size, digest and source matched. Your signing is required. |
| 公开TestFlight／正式App Store / Public TestFlight and App Store | 337未提交公开测试或正式审核 / Not submitted | 公开测试另行安排，315正式版安排未变。 / Public testing is deferred; Build315's formal arrangements remain unchanged. |

## 2026-11-11 iOS 1.8.9（331）渠道核对 / iOS delivery snapshot

详见[331交付记录](releases/builds/FLOE_1.8.9_BUILD331_DELIVERY.md)。 / See the build-specific delivery record.

| 渠道 / Channel | 已核实结果 / Observed result | 来源与边界 / Source and limits |
| --- | --- | --- |
| 内部TestFlight / Internal TestFlight | `VALID`、未过期，Floe QA `IN_BETA_TESTING` | [独立Apple GET](https://github.com/JiangNanGenius/floe-agent/actions/runs/43011242406)通过；撤外测后保留内部组。 / Available internally; retained after external withdrawal. |
| GitHub／Feather | [v1.8.9 stable/latest](https://github.com/JiangNanGenius/floe-agent/releases/tag/v1.8.9)及实时安装源已核验 | [正常发布及awaited下游](https://github.com/JiangNanGenius/floe-agent/actions/runs/43011548978)通过；未签名IPA需自行签名。 / Strict publication and awaited feed passed; your signing is required. |
| 公开TestFlight / Public TestFlight | 按新指令撤回331公开访问及审核 | 撤回后独立GET为 `READY_FOR_BETA_SUBMISSION`、无审核提交，保留内部组；新公测等待重点修复后的新构建。 / Independent GET confirms review withdrawal and internal access retained; a new public build waits for priority fixes. |

重点后续：编辑器助手与普通聊天严格隔离、统一刷新，录音转写／说话人／离开确认，以及服务进度、水平仪、AR、路由跳点、暗色图标、计时界面和扫码。实际实现与验收分别更新；不把它们写进331。 / Follow-up covers editor-assistant isolation and refresh, recording, service progress and Toolbox defects. These are outside331.

## 2026-11-11 iOS 1.8.8（330）先前渠道快照 / Earlier iOS delivery snapshot

日期按悉尼时间；[330交付记录](releases/builds/FLOE_1.8.8_BUILD330_DELIVERY.md)保存不可变源码、实际包摘要及各渠道边界。 / Dates use Sydney time; the build-specific record preserves immutable source, package digests and channel limits.

| 渠道 / Channel | 已核实结果 / Observed result | 来源与边界 / Source and limits |
| --- | --- | --- |
| 内部 TestFlight / Internal TestFlight | 1.8.8（330）：`VALID`、未过期，Floe QA `IN_BETA_TESTING` | [独立 Apple GET](https://github.com/JiangNanGenius/floe-agent/actions/runs/42971538592)成功，内部组可安装。 / Independent readback passed; available to the existing internal group. |
| GitHub | [1.8.8（330）stable/latest](https://github.com/JiangNanGenius/floe-agent/releases/tag/v1.8.8)及未签名 IPA／校验文件已交付 | [正常 unsigned 发布](https://github.com/JiangNanGenius/floe-agent/actions/runs/42971881361)与严格公开读回通过；需自行签名。 / Normal publication and strict readback passed; your signing is required. |
| Feather | [安装源](https://raw.githubusercontent.com/JiangNanGenius/floe-agent/main/feather.json)与330实际 IPA一致 | 同次 awaited Feather 成功，版本、源码、下载地址、大小及 SHA-256 匹配。 / The awaited workflow passed and the live feed matched the exact artifact. |
| 公开 TestFlight / Public TestFlight | 330 未提交 / Build330 not submitted | 不能据内部可安装或 GitHub 公开下载推定公开 TestFlight 可用。 / Internal availability and public unsigned downloads do not establish public TestFlight availability. |

以上保留330交付时的读回；当时报告的传感器、计时、化学删除及生物回收站问题已进入331修复。此前等待硬解再公测的安排已被后续用户指令覆盖，不能据本段历史安排继续发布。 / This retains the dated330 snapshot. Its reported defects were addressed in331; subsequent user directions supersede the earlier release sequencing.

正式 App Store 构建315及既有安排未修改。 / Build315's formal App Store arrangements remain unchanged.

## 2026-11-11 iOS 1.8.7（329）先前渠道快照 / Earlier iOS delivery snapshot

以下保留329交付时的实际读回，不覆盖上方330状态；[329交付记录](releases/builds/FLOE_1.8.7_BUILD329_DELIVERY.md)保留源码、验证、原始等待超时和清理边界。329的公开审核未在本次重新查询。 / This preserves the earlier Build329 readback rather than the current Build330 state. Its public review was not refreshed in this documentation update.

| 渠道 / Channel | 已核实结果 / Observed result | 来源与边界 / Source and limits |
| --- | --- | --- |
| 内部 TestFlight / Internal TestFlight | 1.8.7（329）：`VALID`、未过期，Floe QA `IN_BETA_TESTING` | [独立 Apple GET](https://github.com/JiangNanGenius/floe-agent/actions/runs/42822579064)；内部组可安装。 / Available to the existing internal group. |
| GitHub / Feather | [1.8.7（329）stable/latest](https://github.com/JiangNanGenius/floe-agent/releases/tag/v1.8.7)及[Feather源](https://raw.githubusercontent.com/JiangNanGenius/floe-agent/main/feather.json)均已核验 | 实际 IPA、摘要、arm64 iPhoneOS、不可变源码及源内链接一致；未签名包需自行签名。 / Actual IPA, digest, platform, immutable source and feed link verified; your signing is required. |
| 公开 TestFlight / Public TestFlight | publictest1：一次 `pending_review`，`WAITING_FOR_BETA_REVIEW` | [提交](https://github.com/JiangNanGenius/floe-agent/actions/runs/42823187105)后[独立复查](https://github.com/JiangNanGenius/floe-agent/actions/runs/42823462331)一致；329尚不宣称公开可安装。 / Submitted once and independently checked; public installability is not yet claimed. |

正式 App Store 构建315及既有安排未修改。下表继续保留较早的跨产品核实日期，不以本次iOS交付刷新其他产品状态。 / Build315's formal App Store arrangements remain unchanged. The older cross-product snapshot below retains its own verification date.

## 2026-11-10 渠道核对 / Channel snapshot

核实日期按悉尼时间记录（GitHub／Feather 读取于 2026-11-09 18:37 UTC）。本次只读核对公开元数据与安装源，未重新下载大型安装包或执行设备验收。 / Dates use Sydney time. This read-only check covers public metadata and the feed, without fresh package-download or device acceptance.

| 产品与渠道 / Product and channel | 核实结果 / Observed result | 来源与边界 / Source and limits |
| --- | --- | --- |
| Floe Agent · App Store · iOS / iPadOS | 1.7.74，最低 iOS/iPadOS 26 | [澳大利亚商店](https://apps.apple.com/au/app/id6801209053)与 [Apple 公开查询](https://itunes.apple.com/lookup?id=6801209053&country=au)。本次只核实澳大利亚信息，其他地区以商店为准。 / Australian listing checked; other storefronts may differ. |
| Floe Agent · GitHub / Feather | [1.8.6（326）](https://github.com/JiangNanGenius/floe-agent/releases/tag/v1.8.6) | GitHub latest 指向该版，未签名 IPA、校验文件及公开 provenance 可见；[Feather 源](https://raw.githubusercontent.com/JiangNanGenius/floe-agent/main/feather.json)的版本、构建号和 IPA 地址一致。需自行签名。 / Latest release and feed metadata agree; IPA requires your signing. |
| Floe Agent · Android | [0.1.0-alpha.73](https://github.com/JiangNanGenius/floe-agent/releases/tag/android/v0.1.0-alpha.73) | 已公开预发布，完整 ARM64 APK、组件及校验清单可见；Android 9+。能力和升级限制按该版说明核对。 / Public alpha with APK, component and checksum assets; follow release-specific limits. |
| Floe Bridge · Mac | [1.1.3](https://github.com/JiangNanGenius/floe-agent/releases/tag/floe-bridge-v1.1.3) | DMG 与校验文件可见；同一台 Mac 的伴随程序。 / DMG and checksum listed; same-Mac companion. |
| Floe iOS Bridge | [1.0.0](https://github.com/JiangNanGenius/floe-agent/releases/tag/floe-ios-bridge-v1.0.0) | 未签名 IPA 与校验文件可见；签名与能力要求按该版说明核对。 / Unsigned IPA and checksum listed; follow its signing requirements. |
| Floe Agent · TestFlight | 本次未重新核实 / Not refreshed in this pass | GitHub 或安装源公开不证明 Apple 已处理、内部组可用或公开审核通过；以实际 TestFlight 和[逐版交付记录](releases/README.md)为准。 / Check Apple and build-specific delivery evidence independently. |

[使用手册](USER_GUIDE.zh-CN.md) / [English manual](USER_GUIDE.md) · [空间教程](WORKSPACES_GUIDE.zh-CN.md) / [Workspace guide](WORKSPACES_GUIDE.md)。教程内的适用版本仍需逐项核对，主线未交付修改不能据此算入安装包。 / Follow each tutorial's build-specific availability notes; later source changes are not automatically in published packages.

## 历史快照 / Historical snapshots

下方保留此前各次核实、候选与失败记录，其中“当前”只指其原记录日期。 / Earlier checks, candidates and failures retain their original scope; “current” below refers to the recorded date.

<details>
<summary>展开此前渠道与候选记录 / Earlier channel and candidate records</summary>

文档更新时间 / Document updated: 2026-11-08. 当前摘要见下表，较早版本保留当时记录。审核与到期状态以 App Store Connect/TestFlight 当前显示为准。The first entry records the latest delivery; older entries retain their dated results. Check TestFlight for live approval and expiration.

## 2026-11-08 公开版本摘要 / Public release snapshot

| 产品与渠道 / Product and channel | 当前核实版本 / Verified version | 安装与边界 / Installation and limits |
| --- | --- | --- |
| Floe Agent · App Store · iOS / iPadOS | [1.7.74](https://apps.apple.com/app/id6801209053) | 正式版可通过商店安装和更新，iOS/iPadOS 26+。已核实美国、澳大利亚及中国商店产品信息；以你的商店显示为准。Install and update through the store; availability follows your storefront. |
| Floe Agent · GitHub / Feather | [1.8.5（325）](https://github.com/JiangNanGenius/floe-agent/releases/tag/v1.8.5) | 新功能安装包为未签名 IPA，需自己的签名方式；与 App Store 版本独立。Unsigned newer-feature installer; requires your own signing. |
| Floe Agent · Android | [0.1.0-alpha.59（85）](https://github.com/JiangNanGenius/floe-agent/releases/tag/android/v0.1.0-alpha.59) | Android 9+ ARM64 独立测试版；应用协作、项目软件与编辑保存按发布说明核对，不提供本地模型推理。Separate Android alpha; follow release-specific limits. |
| Floe Bridge · Mac | [1.1.3](https://github.com/JiangNanGenius/floe-agent/releases/tag/floe-bridge-v1.1.3) | 同一台 Mac 上的终端、文件与 MCP 伴随程序，不是 iPad 远程 Mac 服务。Same-Mac companion. |
| Floe iOS Bridge | [1.0.0（18）](https://github.com/JiangNanGenius/floe-agent/releases/tag/floe-ios-bridge-v1.0.0) | 独立本机自动化桥；需具备 Network Extension 能力的签名，该版不接入主 App。Standalone bridge with specific signing requirements. |

App Store、TestFlight、GitHub 和安装源分别更新。GitHub 已公开的 IPA 不代表公开 TestFlight 已开放，历史发布说明中当时的内部测试安排也不代替当前渠道状态。申请测试见[官网表单](https://www.floe-agent.com/#beta)，最新 GitHub 版本见[官网版本中心](https://www.floe-agent.com/releases)。App Store, TestFlight and unsigned downloads are separate channels.

本轮教程以已发布 **1.8.5（325）** 的新工作台为较新功能基线；正式版用户请先查看教程的版本说明。主线后续编辑器修复、原生图片生产者、选区回写、GIS 与 PCB 持续开发不等于已进入该安装包。较早记录保留在下方，不据旧快照判断最新版本。See the [workspace guide](WORKSPACES_GUIDE.md) for build-specific workflows; newer source changes are not automatically part of the published installer.

**下方为历史快照，保留当时记录，不用于判断当前最新状态。** The following dated snapshots are historical.

## 2026-11-06 公开版本摘要 / Public release snapshot

| 产品 / Product | 已核实公开版本 / Verified public release | 安装与边界 / Installation and limits |
| --- | --- | --- |
| Floe Agent · iOS / iPadOS | [1.7.74（315）](https://github.com/JiangNanGenius/floe-agent/releases/tag/v1.7.74) | GitHub IPA 未签名，需自行签名；不代表 App Store 或 TestFlight 已对所有人开放。Unsigned IPA requires your signing; store and beta availability are separate. |
| Floe Agent · Android | [0.1.0-alpha.29](https://github.com/JiangNanGenius/floe-agent/releases/tag/android/v0.1.0-alpha.29) | 独立签名 ARM64 APK，Android 9+；完整包可跨版升级，签名须相同。终端无法启动时检查运行组件更新。Separate signed ARM64 APK; check runtime updates if Linux fails to start. |
| Floe Bridge · Mac | [1.1.3](https://github.com/JiangNanGenius/floe-agent/releases/tag/floe-bridge-v1.1.3) | 同一台 Mac 上的终端、文件与 MCP 伴随程序；不是 iPad 远程 Mac 服务。Same-Mac companion, not an iPad-to-Mac remote service. |
| Floe iOS Bridge | [1.0.0（18）](https://github.com/JiangNanGenius/floe-agent/releases/tag/floe-ios-bridge-v1.0.0) | 独立本机自动化桥，签名需 Network Extension 能力；该版不接入主 App。Standalone local automation bridge with specific signing requirements. |

最新记录请查看[官网版本中心](https://www.floe-agent.com/releases)。GitHub 发布状态不等于 App Store/TestFlight 审核结果；申请内测可从[官网表单](https://www.floe-agent.com/#beta)进入。Latest versions appear in the release centre; GitHub publication does not establish Apple channel availability.

**下方为历史快照，保留当时记录，不用于判断当前最新状态。** The following dated snapshots are historical.

## 1.7.65（306）候选：整合与验证中 / Candidate integration

本轮整合长输入、浏览器多标签与可授权的网站数据、完整工具结果读取、原生 3D 连续编辑与装配／图纸／动画、macOS 挂起存储处理，以及 DeepSeek 搜索、任务内提问、聊天查找和定时任务展示。当前为源码整合状态；完整 App 编译、相关行为测试、固定 iPad 模拟器验收和各发布渠道读回尚未完成。306 尚未上传，不代表已可安装。

The candidate is being integrated. Source and selected component checks do not establish full-App, Simulator or distribution acceptance. Build 306 has not been uploaded. No production App Store publication is scheduled.

## 1.7.64（305）已交付；外部审核仍在等待 / Delivered; external review pending

[305 交付记录](releases/builds/FLOE_1.7.64_BUILD305_DELIVERY.md)保存固定源码、编译与测试、内部 TestFlight、无签名安装包及 Feather 证据。2026-10-30 通过 Safari 重新读取 App Store Connect：最新可见版本仍为 1.7.64（305），Floe QA 与 publictest1 均已关联，显示“正在等待审核”、90 天后过期；此读回不表示外部审核已经通过。

The immutable delivery record separates internal availability from external review. The current Apple page still shows 305 waiting for review; the new candidate does not replace its tag or artifacts.

## 1.7.60（301）内测与无签名已交付，公测已送审 / Delivered; external review pending

Skill Hub 商店布局、版本与依赖准备、模型添加、长输入、工具调用、终端及后台工作收尾已整合。完整 Swift 6 编译、单次 iOS 归档和 424 项相关测试通过，0 失败、0 跳过；真实客体精确安装、离线资源、哈希拒绝与中文字体绘制均通过。[301 交付与边界](releases/testflight/BUILD_301_DELIVERY.md)。

Floe QA 已确认 `VALID`、未过期和 `IN_BETA_TESTING`；publictest1 经 Safari 提交一次，独立读回为一条 `pending_review`／`WAITING_FOR_BETA_REVIEW`。稳定 latest [无签名 Release](https://github.com/JiangNanGenius/floe-agent/releases/tag/v1.7.60)及同次 Feather 已核验实际文件、源码和摘要。App 固定 `f1307f0d`，审核说明单独修正，标签未移动；公开可安装仍待 Apple 批准。

Build 301 is available internally and as a verified stable unsigned Release with a matching Feather feed. All 424 focused tests and local Swift 6/device builds passed. One publictest1 submission awaits review. This round used the existing iPad Simulator; physical-device and live remote-server acceptance are separate. The delivery record includes scoped cleanup and the remaining general Python metadata diagnostic.

## Android 0.1.0-alpha.16（构建 18）已公开预发布并完成下载校验 / Public Android prerelease verified

Android 通道独立于 iOS。当前公开预发布为 Alpha16／构建18；Alpha15／构建17 保留为前一回退版本。[0.1.0-alpha.16](https://github.com/JiangNanGenius/floe-agent/releases/tag/android/v0.1.0-alpha.16)（构建 18，网络工作台首批，源码 `aaeb0a4a`）的唯一签名 ARM64 APK（444,671,339 字节，SHA-256 `404d9da5…`）、对应源码与两行校验文件已在本地独立核验，状态 **PUBLISHED_VERIFIED**；已公开发布，实际公开下载、哈希、标签、源码与版本均已独立读回；三个附件一致，非 draft、prerelease=true、latest=false。Android 预发布不占用 iOS Latest；iOS latest 按实际 Releases 读回（本次 `v1.7.64`／build 305）。

能力现状（Alpha16）：自备云端 Key（BYOK）的 AI 对话与任务、历史与附件、服务商与凭据管理、MCP 连接与单次授权、设备端 Linux 环境与终端／作业、文件工作区、带补全与运行输出的代码 IDE、Git、浏览器、内置 Office 查看与 DOCX／XLSX／PPTX 基础编辑（工作副本另存，保护原文件），以及手机网络工作台（Wi‑Fi 扫描／信道／信号变化、DNS、Ping、TCP、HTTPS 与六个共用 Agent 工具）、手机列表优先与文本／代码全窗口、PDF／图片只读全窗口、终端分阶段计时。不含本地模型；完整 G07 的局域网发现、测速、持续监测／通知、报告／覆盖与抓包分析，以及画布、语音与 Skill Hub 商店仍未进入本版。代表性验证：三星 Android 13 实机与 API37／16 KiB 平板模拟器覆盖安装并保留历史与模型配置，完成手机文档全窗口／PDF／PNG、平板展开布局、原生网络 DNS／TCP／HTTPS／ICMP 检查，以及原生 Wi‑Fi 扫描验收（status ok，`06:17:25Z`，26 个 AP、2.4GHz／5GHz、11 个唯一信道 1／6／7／8／9／11／36／40／48／100／132、RSSI −92..−21 dBm、测量时缓存 157ms、未截断；精确定位经系统对话框授予，Nearby 未被要求，无后台定位）。已知限制：平板为模拟器，未声称 RF 平板、实体压感笔或受保护 PDF 全矩阵；Office 编辑矩阵沿用 G06 已接受证据。详见 [FloeAndroid/README.md](../FloeAndroid/README.md) 与[实施记录](FLOE_ANDROID_PROGRESS.zh-CN.md)。

The Android channel is separate from iOS. The latest Android prerelease is 0.1.0-alpha.16 (build18); Alpha15 remains the preceding rollback version. The 0.1.0-alpha.16 release (build 18, first network-workbench batch, source aaeb0a4a) has its single signed ARM64 APK (444,671,339 bytes, SHA-256 404d9da5…), corresponding source and two-line checksum published and verified (PUBLISHED_VERIFIED). Public download bytes and SHA-256, immutable tag/source, version and the exact three assets have now been read back successfully; draft=false, prerelease=true, latest=false. The prerelease does not occupy iOS Latest; iOS latest is read from actual Releases (v1.7.64/build 305 at this check). Release coverage: BYOK cloud chat and tasks, history and attachments, providers and credentials, MCP with single-grant approvals, the on-device Linux environment with terminal and jobs, the file workspace, the code IDE with completion and run output, Git, browser, built-in Office viewing and basic DOCX/XLSX/PPTX editing, plus the phone network workbench (Wi‑Fi scan, channels and signal history, DNS, Ping, TCP, HTTPS and six shared agent tools), list-first phone files with full-window text/code and read-only PDF/image previews, and terminal phase timing. No local model; full G07 networking (LAN discovery, speed tests, continuous monitoring and notifications, reports and coverage, capture analysis), Canvas, voice and the Skill Hub store are not in this build. Representative verification used a Samsung Android 13 phone and an API 37/16 KiB tablet emulator with data-preserving installs; the native phone Wi‑Fi scan passed (status ok, 06:17:25Z, 26 APs on 2.4GHz and 5GHz, 11 unique channels 1/6/7/8/9/11/36/40/48/100/132, RSSI -92..-21 dBm, cache age 157 ms at measurement, not truncated; precise location was granted through the system dialog, Nearby was not required and no background location is claimed). Known limits: tablet evidence is emulator-only; no RF tablet, physical stylus or full protected-PDF matrix is claimed; Office editing retains the accepted G06 evidence. See [FloeAndroid/README.md](../FloeAndroid/README.md) and the [implementation record](FLOE_ANDROID_PROGRESS.zh-CN.md).

## 1.7.57（298）内部与无签名已交付，公测待审 / Delivered; external review pending

语音结束判断、暂停与恢复、中心图标及工具记录滚动加载已更新，专业数据集统一到搜索入口。完整 Swift 6 编译、259 项相关测试（0 失败、0 跳过）和设备归档通过；模拟器图标最大间隔 67 ms，真机听感与打断质量仍单独判断。[298 修复与交付记录](releases/repairs/FLOE_VOICE_INTERACTION_SEARCH_BUILD298_20261025.md)。

Floe QA 已独立确认 `VALID`、未过期、`IN_BETA_TESTING`；publictest1 只提交一次，重开后为“正在等待审核”。[稳定无签名 Release](https://github.com/JiangNanGenius/floe-agent/releases/tag/v1.7.57)与同次 Feather 已独立核验。授权 iPad 已实际启动 298，两类 Skill 的正式安装与调用继续验收。

Build 298 passed all 259 focused tests, full Swift 6 compilation and the device archive. Internal and verified unsigned/Feather delivery are available; external review is pending. The authorized iPad launched 298. Physical speech quality and real Skill installation retain their separate evidence boundaries.

## 1.7.56（297）内部与无签名已交付，公测待审 / Delivered; external review pending

连续语音共享播放路径已修复转换器重复创建、实际输出帧数记账和失败重试分类。完整 Swift 6 编译、83 项相关测试（0 失败、0 跳过）与设备归档通过；真机听感、语音界面帧率和麦克风打断效果不以模拟器结果替代。[297 修复与交付记录](releases/repairs/FLOE_VOICE_PLAYBACK_BUILD297_20261025.md)。

Floe QA 已独立核验 `VALID`、未过期、`IN_BETA_TESTING`。publictest1 提交一次，重新打开后为“正在等待审核”。[稳定无签名 Release](https://github.com/JiangNanGenius/floe-agent/releases/tag/v1.7.56)及同次 Feather 已核验实际文件、摘要、源码和链接。源码已合并 main，本轮分支及无用产物已清理，实测释放 11.84 GiB。

Build 297 repairs shared continuous-voice resampling, played-frame accounting and refusal handling. All 83 focused tests and the device archive passed. Internal installation and verified unsigned/Feather delivery are available; publictest1 awaits review. Physical voice-screen performance and acoustic interruption remain separate acceptance boundaries.

## 1.7.55（296）内部与无签名已交付，公测待审 / Delivered; external review pending

本轮修复连续语音收尾导致回答未播报，以及增强语音朗读生成预算不足的问题。Swift 6 完整 App 编译、115 项相关测试（0 失败、0 跳过）和单次设备版归档通过；真实 Mac CoreML 数字朗读反例已完成前后对照，本轮未使用真机。[296 修复与交付记录](releases/repairs/FLOE_CONTINUOUS_VOICE_BUILD296_20261025.md)保留失败、验证和清理边界。

Floe QA 已核验 `VALID`、未过期和 `IN_BETA_TESTING`；publictest1 只提交一次，重新打开后为“正在等待审核”。[稳定无签名 Release](https://github.com/JiangNanGenius/floe-agent/releases/tag/v1.7.55)及同次 Feather 已完成独立文件、摘要、源码和链接核验。正式 App Store 275 保留原状。

Build 296 repairs continuous-voice finalization and enhanced read-aloud frame budgeting. All 115 focused App-host tests and full Swift 6 compilation passed; native Mac inference and the device archive are recorded separately from physical-device acceptance. Internal testing and verified unsigned/Feather delivery are available; publictest1 is waiting for Apple review. [295 记录](releases/repairs/FLOE_VOICE_SEARCH_BUILD295_20261025.md)保留上一批八项范围及本次重新打开的问题。

## 1.7.49（290）内部与无签名已交付，公测待审 / Delivered; external review pending

后台位置短修复已合并 main：首次授权、按需后台位置工具、天气／附近查询链路及取消／超时保护已完成。Swift 6 完整 App／测试编译、80 项定向测试、既有 iPad 模拟器检查和设备归档通过；真实 GPS 与后台时长未冒充已验收。[290 交付记录](releases/testflight/BUILD_290_DELIVERY.md)保留完整渠道、验证与清理边界。

内部 Floe QA 已独立核验可安装；[稳定无签名 Release](https://github.com/JiangNanGenius/floe-agent/releases/tag/v1.7.49)和 Feather 实际文件／在线订阅回读一致。publictest1 已提交一次，独立回查为 `WAITING_FOR_BETA_REVIEW`、一条 `pending_review`，外部可安装仍待 Apple 批准。源码与完成记录已推送，本轮分支和无用产物已清理。[本轮完成记录](FLOE_LOCATION_SHORTFIX_20261023.md)。

The location short fix is delivered internally and as a verified stable unsigned Release with matching Feather data. Publictest1 has one submission waiting for review. Qualification used the existing iPad Simulator; physical GPS and background duration are not claimed. Source integration and scoped cleanup are complete.

## 1.7.48（289）内部与无签名已交付，公测待审 / Delivered; external review pending

[289 完成记录](FLOE_VOICE_CLOSURE_20261023.md#build-289-completed-delivery)保留连续语音、小语音包、个性化、更新管理及外部导入的交付证据。内部 Floe QA 可安装，稳定无签名 Release 与 Feather 已回读；现有 publictest1 已送审一次，记录时为 `WAITING_FOR_BETA_REVIEW`，不代表外部已批准。原活动计划已经完成，不再列作未交付批次。

Build 289 completed its internal and unsigned delivery. One publictest1 submission was independently verified waiting for review; see the linked completion record for qualification and cleanup boundaries.

## 1.7.47（288）内部可安装，无签名包与 Feather 已交付 / Internal and unsigned available

[288 交付记录](releases/testflight/BUILD_288_DELIVERY.md)保留本地构建、207 项宿主测试、内部可安装、稳定 GitHub 安装包及 Feather 回读证据。公开 TestFlight 尚未提交：API 审核说明写入返回 403，网页路径等待 Apple 验证；这不是外部可安装状态。当前反馈涉及的真实语音链路和模型内存问题进入上述修复批次。The delivery record separates internal availability, unsigned publication and the unfinished external submission; current microphone and memory defects are being repaired in the active batch.

以下保留此前发布时的记录。The entries below retain earlier release records.

## 1.7.44（285）候选集成中，尚未交付 / Candidate integration, not delivered

签名快捷指令模板、计划结束清理、文件分享字节保留及 File Provider 修复已进入共同候选。实际系统导入、原生计划选择和稳定 ID 保存已有模拟器证据；完整 App 交接、异常与结束清理尚待本批复验。新反馈追加 Office 打印／PDF 导出真实预览和 Excel 设置闭环，已纳入同一候选，完成代码后集中验证。仅生成模板、提交代码或推进版本号均不代表 285 已可安装。The signed schedule template and system-file repairs are integrated; actual simulator import and stable plan selection are recorded. App handoff and cleanup checks remain pending. Office PDF/print preview and Excel page options are part of this candidate. Build 285 is not yet delivered.

## 1.7.43（284）内部可安装，无签名包与 Feather 已交付 / Internal and unsigned available

- 系统“运行定时任务”动作、计划选择、精确运行返回、实例去重和恢复已集成；完整 App／Swift 6 对象编译、45 项适用宿主用例及实际系统动作／中文摘要检查完成。模拟器模型不可用；时间触发器登记不能证明无人值守执行，设备边界见[验证记录](releases/repairs/FLOE_S4_SCHEDULING_20261021.md)。The selected-schedule action and recovery are integrated and qualified; physical unattended behavior is not claimed.
- [内部上传](https://github.com/JiangNanGenius/floe-agent/actions/runs/39587359107)及[独立 Apple 回读](https://github.com/JiangNanGenius/floe-agent/actions/runs/39589699551)成功：`VALID`、未过期、唯一 Floe QA／`IN_BETA_TESTING`。**内部可安装**。原 App、匹配符号和实际上传 IPA 已保存；云端没有重编 App。Internal availability is independently verified; the actual uploaded package and matching symbols are retained.
- [稳定 latest Release](https://github.com/JiangNanGenius/floe-agent/releases/tag/v1.7.43)及[同次 awaited Feather](https://github.com/JiangNanGenius/floe-agent/actions/runs/39589691700)独立回读通过，仅无签名 IPA、`.sha256` 与必要来源文件。IPA SHA-256 `53620fe9230c44fdacb4c198839321ed12e186a7fa970dc9d36b8e61bf0af2e6`，实际 801,604,177 字节；在线订阅的地址、版本、源码、大小与摘要全部匹配。The canonical unsigned trio and live feed match; installation outside TestFlight requires signing.
- 用户单次授权仅补中文发布说明标题并修正 `v1.7.43` 至 `a5042e27`；与实际编译源码 `8722c5cb` 的整个 App 树相同，原标签及失败记录保留。两份私有传输草稿、两份本地传输 ZIP 与重复展开的 App 已删除，实测外置卷净增加 3,290,484,736 字节（约 3.06 GiB）；保留当前包、11 份匹配符号、必要恢复和下一组明确复用的依赖缓存。没有启动中的模拟器。The approved copy-only correction reused the same App; staging and redundant outputs are cleaned, with recovery evidence retained.

## 1.7.42（283）内部可安装，无签名包已交付；公开送审一次等待审核 / Internal and unsigned available; one external submission waiting for review

- Office 自动保存、助手区域查看／真实导出、PDF／打印设置、Excel 荧光笔及手记冲突修复、S3-D 文件结果和联网内容来源已集成。本地实际 7 项最终相关用例全部通过；原表格颜色误差 0、网格保留率 100%，此前定向证据保留。
- [内部上传](https://github.com/JiangNanGenius/floe-agent/actions/runs/39552556058)成功，Apple `VALID`、未过期，现有 Floe QA／`IN_BETA_TESTING`。**内部可安装**。[稳定最新版 Release](https://github.com/JiangNanGenius/floe-agent/releases/tag/v1.7.42)及[同次 Feather](https://github.com/JiangNanGenius/floe-agent/actions/runs/39552615636)独立回读通过，IPA SHA-256 `bb69c39319d6d1eff2068c4f490045c70c4b636cb6d5c9cfd0e39cce5ce25f31`。
- `v1.7.42` 固定至 `c0d56124`；在用户授权下只补两份说明修正标签，App 树与本地归档源码 `e4d778c7` 一致，没有重建。源码合入 main，任务分支、私有传输草稿、一次性编译和展开副本已清理。2026-10-21 通过已认证 Safari 保存 283 专属审核备注、加入现有 `publictest1` 并送审一次，Safari 显示正在等待审核；[独立 GET-only 回读](https://github.com/JiangNanGenius/floe-agent/actions/runs/39566861939)确认构建 `3b67cbac…` `VALID`／未过期、`IN_BETA_TESTING`、外部 `WAITING_FOR_BETA_REVIEW`、群组已关联、恰有一条 `pending_review` 且 issues 为空。**外部可安装仍待 Apple 批准**；275 正式提交与已有 281／282 申请保持不变，未重复查询或提交 281／282。
- Physical Pencil feel and printer output remain device checks. The unsigned IPA requires signing; internal availability does not imply external approval. [283 交付与边界 / Delivery and limits](releases/testflight/BUILD_283_LOCAL_VERIFICATION.md)。

## 1.7.41（282）内部可安装，公测已送审，无签名包已交付 / Internal available; external review pending; unsigned delivered

- 不可变 `v1.7.41` → `268e21cb8aaaf13c92f3b35a07e57ae1071126ee`，本地 Xcode 27 设备归档及匹配符号已保存；同源包由云端只签名／打包，没有 App 重建。
- 当前 Office 页面的未保存笔迹进入助手请求；编辑器提交后可新增数字、求和、保存回读；移除永久魔棒命令，修复实时捏合及落笔预览。S3-A／B／C 的初始化、草稿队列和精确运行查询／文本已集成。文件结果和真实定时留 D／S4。Current Office ink and editing paths plus A/B/C are integrated; files and actual scheduling remain next.
- [内部上传](https://github.com/JiangNanGenius/floe-agent/actions/runs/39478307360)与[独立只读回查](https://github.com/JiangNanGenius/floe-agent/actions/runs/39482127761)成功：VALID、未过期、现有 Floe QA／IN_BETA_TESTING，**内部可安装**。随后按新增授权通过 Safari 向现有 publictest1 送审一次；[独立回读](https://github.com/JiangNanGenius/floe-agent/actions/runs/39493804095)确认为 `WAITING_FOR_BETA_REVIEW`、唯一一条 `pending_review`、群组已关联。外部可安装仍待 Apple 批准；275 正式提交及已有 281 申请未改，不重复送审。Internal installation is verified; one publictest1 submission is waiting for Beta Review. External installation awaits approval.
- [稳定最新版 Release](https://github.com/JiangNanGenius/floe-agent/releases/tag/v1.7.41)与[同次 Feather 发布](https://github.com/JiangNanGenius/floe-agent/actions/runs/39479921433)成功；仅无签名 IPA／校验及精简来源文件。SHA-256 `7fac824e544f0c75d52d69317e71616799c2ddfe090836eddc208cc6b50f0dff`，实时 Feed 的版本／源码／地址／大小／摘要独立匹配。Installation outside TestFlight requires the user's own signing.
- 原失败和通过证据保留，仅补验受影响用例；模拟器关闭，任务分支、私有 draft、缓存与展开副本已清理。真实 Pencil 手感／压力／手掌误触及联网手写识别准确率仍不以模拟器证明。[282 交付](releases/testflight/BUILD_282_LOCAL_VERIFICATION.md) · [Office 验收](releases/repairs/FLOE_OFFICE_ASSISTANT_LIVE_INK_20261021.md) · [C 验收](releases/repairs/FLOE_SHORTCUTS_S3C_20261021.md)。

以下 A／B 记录保留源码阶段当时的结果；现已随 282 集成，不再等待独立安装包。The dated source-stage records below are now integrated in build 282.

## S3-B 草稿队列源码已完成 / Durable shortcut drafts qualified

验收源码 `88dc1b71487a5906cbae96903d38504bfe536a4b`：连续草稿不覆盖、顺序领取、旧数据迁移、落盘回执及失败／重启恢复完成；真实存储探针 34 项通过，完整 App／测试宿主编译通过，原生 **62 通过、0 失败、0 跳过**。源码推送 main，S3-C 运行查询与文本结果已启动；安装包随后续集成，现有 281 不变。[验收记录](releases/repairs/FLOE_SHORTCUTS_S3B_20261020.md)。The source stage is qualified; hosted production Intent/Home paths are distinct from system Shortcuts/Siri dispatch and physical-device acceptance.

## S3-A 初始化源码已完成 / Shortcut initialization source complete

实现源码 `91269c602a01a2c5cdf926aad5759521741dc0b1`：修复 App／旧快捷指令的共享准备、并发、失败重试及取消；完整本地 App 编译通过，实际 App 宿主定向 9 项通过、0 失败、0 跳过，生产 helper 检查 25 项通过。本小包不改版本和已发布安装包，下一小包 S3-B 草稿队列。[验收记录](releases/repairs/FLOE_SHORTCUTS_S3A_20261020.md)。Source qualification is complete; it awaits a future integrated installable build. Hosted actual-intent entry is distinct from operating-system Shortcuts/Siri dispatch and physical-device testing.

## 1.7.40（281）内测可安装，无签名包已发布，外测待审 / Internal available; unsigned published; external review pending

- 不可变 `v1.7.40` 固定源码 `57ed0b78b9fa58c4dce140f45c6a359295b26dd1`，已合并 `main`。本地 Xcode 27 Release 归档成功，原始设备包、匹配符号和哈希已保留；同源包由云端仅做打包证明或签名上传，没有云端 App 重建。Immutable source is merged into main; the local Xcode 27 archive succeeded, and its original device package and matching symbols are retained. Cloud steps reuse that package without rebuilding the App.
- [稳定最新版 Release](https://github.com/JiangNanGenius/floe-agent/releases/tag/v1.7.40) 与 Feather 已交付无签名 IPA／校验文件；[同一次发布流程](https://github.com/JiangNanGenius/floe-agent/actions/runs/39380604459)成功。独立核对标签、源码、实际 arm64 设备包、远端摘要、来源证明、latest 指针及实时订阅全部通过，IPA SHA-256 为 `713e4bd59e3e829536888cb46af156998ac38520b44f5b2d89a5a98a450d72c5`。Stable latest Release and Feather carry the verified unsigned IPA and checksum; independent source, device-binary, digest, attestation and feed checks passed. Installation requires your own signing.
- TestFlight：[仅签名上传](https://github.com/JiangNanGenius/floe-agent/actions/runs/39381021373)成功；[独立只读回查](https://github.com/JiangNanGenius/floe-agent/actions/runs/39382971227)确认 281 为 `VALID`、未过期、`APP_STORE_ELIGIBLE`，现有 Floe QA 为 `IN_BETA_TESTING`，**内部可安装**。Independent readback confirms VALID, unexpired and available in the existing internal Floe QA group.
- 外测：API 在首个审核备注写入处返回 403，未关联或提交；随后通过已登录的 Apple 网页保存定稿备注并向现有 `publictest1` 送审一次。[独立回查](https://github.com/JiangNanGenius/floe-agent/actions/runs/39383590223)确认群组已关联、恰有一条 `pending_review`、`WAITING_FOR_BETA_REVIEW`、备注匹配且 issues 为空。外测等待审核批准，原正式 App Store 提交保持不变。The existing publictest1 group received one web submission after the API refused the first write; readback confirms one pending review and matching notes. External installation awaits approval; the formal App Store submission is unchanged.
- 2026-10-20 [再次只读回查](https://github.com/JiangNanGenius/floe-agent/actions/runs/39399876835)：281 仍为 `VALID`、未过期，`publictest1` 已关联，恰有一条 `pending_review`／`WAITING_FOR_BETA_REVIEW`，审核备注匹配且 issues 为空；保留现有申请，不重复送审。Latest readback confirms one existing pending external review; no duplicate submission was made.
- 本轮 Office 笔点及直接受影响边界共 12 项 App／真实引擎用例通过，0 失败、0 跳过；保留此前实时缩放、手记预览与音乐验收。本次公开 IPA 中原生组件、浏览器和四首音乐与验收产物一致。真实 Pencil 压感、防误触和设备手感继续由用户真机反馈确认。Twelve affected App/native-engine cases passed; prior zoom, Notes-preview and music evidence is retained. Physical Pencil acceptance remains with the user. [修复与验收](releases/repairs/FLOE_OFFICE_PENCIL_S1_20261020.md) · [发布说明](releases/notes/RELEASE_NOTES_1.7.40_BUILD_281.md)。

## 1.7.34（275）内部可用；未提交外部审核 / Internal available; no external submission

- `project.yml` 声明 **1.7.34 (275)**。2026-10-16 由冻结源码 `084ef9087fe50752a4ae2212a097a409cca02fdf`（标签 `v1.7.34`）完成本地 Xcode 27.0（27A266a）Release 归档，复用已核验的本地产物做最小云端签名上传（未重编 App，[运行 38848176447](https://github.com/JiangNanGenius/floe-agent/actions/runs/38848176447)）；独立只读回读 Apple：构建 `a75934ba…` `VALID`、未过期、`APP_STORE_ELIGIBLE`，现有内部 Floe QA 组 `IN_BETA_TESTING`（[38849845297](https://github.com/JiangNanGenius/floe-agent/actions/runs/38849845297)）——**内部可安装**。签名 IPA 已下载并独立校验（sha256 `f817b0f6…`；codesign 深度严格校验通过；内置重建 shell/text UUID 与归档一致；App、扩展与 16 个 framework 均带隐私清单）。
- 本轮完成首轮审核所需隐私清单闭环（App、Screen Share、16 个嵌入 framework；`shell`/`text` 以受审 patch 定向重建移除无理由的 statfs 调用），语言解析改用公开 Locale API，反馈图片字段与服务契约一致，存储文件系统门控改用公开 API。测试：打包隐私测试 20/20、App 宿主语言/存储 31 项与反馈回归 57 项通过；重建模拟器切片的 find/wc/tail 组件宿主冒烟如实记录（`tail -f` 取消不停止为 pinned 与 patched 共有的既有引擎限制）。详见[本地核验与交付记录](releases/testflight/BUILD_275_LOCAL_VERIFICATION.md)与[隐私修复与验证记录](releases/repairs/FLOE_PRIVACY_MANIFESTS_20261016.md)。
- 边界：未加入 publictest1、未提交 App Review、未发布 GitHub/Feather/官网/内容包、未恢复定时任务；正式审核提交、ASC 网页与账户法律动作仍在主协调/用户。实际审核与到期状态以 App Store Connect/TestFlight 为准。

## 1.7.33（274）内部可用；已送 publictest1 等待审核 / Internal available; submitted to publictest1, waiting for Apple review

- `project.yml` 声明 **1.7.33 (274)**。2026-10-15 由冻结源码 `0de810f08639315ba38ff82607e2da1fcf596f26`（标签 `v1.7.33`）完成本地 Xcode 27 归档，复用已核验的本地产物做最小云端签名上传（未重编 App，[运行 38805969523](https://github.com/JiangNanGenius/floe-agent/actions/runs/38805969523)）；独立只读回读 Apple：构建 `320f0efa…` `VALID`、未过期、`APP_STORE_ELIGIBLE`、现有内部 Floe QA 组 `IN_BETA_TESTING`（[38808283515](https://github.com/JiangNanGenius/floe-agent/actions/runs/38808283515)）——**内部可安装**。签名 IPA 已下载并独立校验（sha256 `2d54b5ad…`，codesign 深度严格校验通过，版本/SDK/UUID 与本地归档一致）。
- 该构建随后一次性加入现有外部组 `publictest1` 并只提交一次 Beta 审核（网页完成；[只读回读 38810115700](https://github.com/JiangNanGenius/floe-agent/actions/runs/38810115700)：`WAITING_FOR_BETA_REVIEW`、唯一 `pending_review`、组已关联、issues 为空）。**外部等待 Apple 审核，不能称为已公开可安装**；审核通过是后续独立状态。API 送审路径保持失败关闭：唯一一次尝试在首个 App 级元数据写入处收到 Apple `HTTP 403 FORBIDDEN_ERROR`，无部分写入；发布助手已按规范化文本比较已有审核备注（打包提交 `ba3f5c71`），仅有空白差异时不再尝试该写入。
- 本轮授权：完成质量门后新版本**可提交现有 publictest1 公测**，已执行；1.7.28（269）仍仅内部，不提升。更早记录（273、271 等）为本页历史，实际审核/到期状态以 App Store Connect/TestFlight 为准。详见[本地核验与交付记录](releases/testflight/BUILD_274_LOCAL_VERIFICATION.md)与[发布说明](releases/notes/RELEASE_NOTES_1.7.33_BUILD_274.md)。

## 1.7.32（273）内部交付（历史）/ Internal delivery (historical)

- `project.yml` 声明 **1.7.32 (273)**。2026-10-15 由冻结源码 `29937dc025267bacd89434cc092b3906c99b93ee`（标签 `v1.7.32`）完成本地 Xcode 27 归档，复用本地产物签名上传（未重编 App），独立回读 Apple `VALID`、未过期、现有内部 Floe QA 组 `IN_BETA_TESTING`；未提交 publictest1、未外审、未对外发布。详见[发布说明](releases/notes/RELEASE_NOTES_1.7.32_BUILD_273.md)与[273 修复记录](releases/repairs/FLOE_273_TEMPORARY_SUBAGENT_REPAIR.md)。Build 273 is the previous internal Floe QA build; no external submission or publication was performed.

## 1.7.30（271）紧急修复：内部可用，已送 publictest1 等待审核 / Internal available; external review pending

- `v1.7.30` 固定源码 `bdb79bf8751ba67676e2a57e6916fd6ca8d6d151`。名称整理保留中文、emoji、横杠、下划线及小数点；蓝牙改为实际扫描/连接时初始化，并提前拒绝无效 GATT UUID。Immutable hotfix source preserves meaningful Unicode and identifier punctuation; Bluetooth starts on demand and validates GATT UUIDs before the system API.
- 本地 Xcode 27 完整 App 编译及 Release 归档成功；43 项针对性测试、iPad/iPhone 保存与重启验收通过。真实服务商完整配置已保存，重启后使用 Keychain 凭据获得预期模型回复；数据库读回模型 ID 与 128K/4K 参数一致。[本地验收](releases/testflight/BUILD_271_LOCAL_VERIFICATION.md)。Full local build/archive, scoped tests, both UI flows and a restarted real-model request passed.
- 本地归档、匹配符号及哈希已保留；传输包 SHA-256 `052290d8038db81184e6e05203906952fe0c1b841c3cc7a53d75689b2beb7892`，App/dSYM UUID `DC35A10D-5E43-39A8-9C2C-B90EADF425D1`。[仅签名上传38208178806](https://github.com/JiangNanGenius/floe-agent/actions/runs/38208178806)成功；Apple `VALID`、未过期、Floe QA `IN_BETA_TESTING`。随后网页送审与[独立只读核验38209568536](https://github.com/JiangNanGenius/floe-agent/actions/runs/38209568536)确认 publictest1 已关联、仅一条 `pending_review`，外部状态 `WAITING_FOR_BETA_REVIEW`，双语测试说明与审核备注一致、issues 为空。Internal installation is available; external installation awaits review.
- 本轮不等待完整云端 CI；仅签名上传使用现有云端能力。蓝牙真机授权、外设连接与 iOS 26 实机仍待设备验证。No full cloud matrix; physical BLE and iOS 26 device acceptance remain open.

## 1.7.29（270）内部可用；已送 publictest1，等待 Apple 审核 / Internal available; submitted to publictest1, waiting for Apple review

- 不可变 `v1.7.29` 固定源码 `3286444c2c167f2a49305785dc78a06f60402ece`（版本检查点，位于已验收功能提交 `3c0e6fbd` 之上），并已合并 main（文档提交 `13d4dfc0`…`89473c22` 随行）。Immutable tag/source merged into main with its docs-only follow-ups. Earlier local candidate 1.7.28（269）remains internal-only and was never promoted.
- 本地 Xcode 27.0（27A266a）/ iPhoneOS 27.0 Release 设备构建成功，签名前已立即留存设备包、匹配 dSYM/UUID、SHA-256 与 provenance；该精确产物经私有 draft 传输由云端仅做签名/校验/上传（未重新编译 App）：[签名与内部核验](https://github.com/JiangNanGenius/floe-agent/actions/runs/38137064773)。App 二进制 `7519d466…`，传输包 `5d1f00ee…`（877,827,483 B），App/dSYM UUID `F12587B9-E443-3105-92C0-46D18B12BE22`。本地核验细节见 [BUILD_270_LOCAL_VERIFICATION.md](releases/testflight/BUILD_270_LOCAL_VERIFICATION.md)。
- 内部核验：Build 270 为 `VALID`、未过期、`APP_STORE_ELIGIBLE`，现有 Floe QA 组 `IN_BETA_TESTING`，中英文测试说明已读回（独立 GET-only [回读](https://github.com/JiangNanGenius/floe-agent/actions/runs/38139400836)）。内部 TestFlight 可安装。Independent readback confirms VALID, unexpired, APP_STORE_ELIGIBLE and existing Floe QA availability.
- 公测 publictest1：先在 API 提交时被 Apple 以 **HTTP 403 `FORBIDDEN_ERROR`** 拒绝首个写入（`PATCH /v1/betaAppReviewDetails`，当前 API 密钥缺少 App 级审核信息写权限；未附着、未提交、无部分写入，[只读回读](https://github.com/JiangNanGenius/floe-agent/actions/runs/38139655286) 保留）。随后主协调通过已登录的 App Store Connect 网页保存最终审核备注（读回 3,588 字符与仓库文件严格一致）并把 270 加入现有 publictest1 送审一次。独立只读 API [回读 38141425415](https://github.com/JiangNanGenius/floe-agent/actions/runs/38141425415) 确认：`VALID`、未过期、`IN_BETA_TESTING`、`publictest1` 已关联（`attachedToBuild true`）、提交状态 `WAITING_FOR_BETA_REVIEW`（submission count 1，`pending_review`）。**外审批准是独立门槛，尚未批准、尚不因此对外可安装。** The API write was refused with 403 (no partial write, retained); the existing authenticated web flow then submitted build 270 to publictest1 once, and the independent API readback confirms the waiting-review state. External approval remains pending.
- 到期与审核状态实时变化：以 App Store Connect/TestFlight 当前显示为准；不要用本页替代实时检查。Live expiry/review state must be re-checked in App Store Connect.
- 实测边界：T7 已验收 iPhone 全屏 3D 相机保持/返回与全屏取消（PNG26–30）；iPad 在系统标准最大字体下的创作首页与设计表单已通过（PNG31），**辅助功能特大字体未测试**；分屏/窗口化未验收——窗口边缘交互曾出现未定因黑屏（进程存活、无特定崩溃报告，重启设备后 Floe 正常，PNG32/34）。实体设备流畅度属用户验收。禁止把本页读作外审已通过。iPhone fullscreen 3D camera/cancel acceptance passed; iPad largest standard text passed (PNG31); accessibility extra-large text untested; split-window unqualified after an unconfirmed windowing black frame (process alive, device restarted normally); physical-device fluidity belongs to the user.

## 渠道只读复核 / Channel readback · 2026-10-09

- GitHub 与 Feather/AltStore 分发已于 2026-10-09 补齐至 **1.7.24（265）**；GitHub 为预发布，IPA 未签名，需自行签名。latest 稳定版仍为 1.7.0（241）。GitHub prerelease and source feed now carry **1.7.24 (265)**; the IPA requires your own signing. Stable latest remains 1.7.0 (241). [分发核验 / Distribution verification](releases/verification/RELEASE_DISTRIBUTION_1.7.24_20261009.md).
- Apple GET-only 核验（2026-10-09）：Build 265 为 `VALID`、未过期，内部 `IN_BETA_TESTING`，publictest1 外部状态 `WAITING_FOR_BETA_REVIEW`，检查 issues 为空。Apple readback confirms VALID, unexpired, internal availability and external review still pending; no submission or membership was changed. [只读核验 / Readback](https://github.com/JiangNanGenius/floe-agent/actions/runs/37872109678).
- 官网与源码版本不等于全部渠道同时可安装。Gitee 仅作源码与发行记录同步，不作为 App 下载加速或 Linux 自动回退。Website/source version does not establish installation availability across channels. Gitee synchronizes source and releases; it is not an App accelerator or automatic Linux fallback.

## 1.7.24（265）内部可用，公测待审 / Internal available, external review pending

- 不可变 `v1.7.24` 固定 `246d6c038f0a3f7ec7d7d9f7e19d074f13601bec`，已合并 main。Xcode 27A266a / iphoneos27.0 本地 Release 完成，App 与 dSYM UUID 匹配；相关定向测试和真实模型闭环通过，不宣称完整云端 CI 或实体设备验收。Immutable tag/source merged into main; local Release and matching symbols retained. Focused verification and the real-model loop passed; full cloud CI and physical-device acceptance are not claimed.


- 真实模型图纸助手闭环已通过：能力／图元查询、确定性测量、单图元移动提案、界面预览和确认、保存重开。独立 LibreDWG 回读确认目标直线从 (0,0)–(10,10) 变为 (1,0)–(11,10)，保存哈希匹配，通知送回原会话。最终 Xcode 27 设备构建已通过。The real-model Drawing Assistant loop passed queries, measurement, a one-entity move proposal, UI preview/confirmation and save/reopen. Independent LibreDWG confirmed the expected coordinates and saved hash; the decision reached the original conversation. The final Xcode 27 device build passed. Earlier checks below apply to their tested revisions.

- 二维 DWG/DXF 应用内编辑与 `cad.document`、图纸助手（图纸助手/Drawing Assistant）、Office 共享命令目录 `document.office.edit`、手记提案/精确搜索/PDF 与 `.floenote` 导出、画布矢量图纸节点与媒体子工程文件化备份（已含 CAD 草稿和修订素材，19 项备份定向测试通过）、图片/视频细化。In-app 2D DWG/DXF editing and `cad.document`, Drawing Assistant, the shared Office `document.office.edit` catalog, Notes propose/exact-search/PDF and `.floenote` export, vector Canvas drawing nodes and file-backed media child-project backups (including CAD drafts and revision assets, covered by 19 focused backup tests), plus image/video refinements.
- 历史：开发期分支 `codex/build265-creative-cad` 已合并 main 并删除；`project.yml` 1.7.24（265）。模拟器完整 App 构建通过、19 项定向 App 测试通过；CAD-in-Canvas 已在 iPad 模拟器 CUA 中两次“加线/加圆→保留草稿→重开→完成到同一节点”，独立 LibreDWG 复读 LINE1/CIRCLE2→LINE2/CIRCLE3，原节点哈希不变。Historical: the development branch `codex/build265-creative-cad` was merged into main and deleted; `project.yml` 1.7.24 (265). Simulator App build + 19 focused tests pass; CAD-in-Canvas verified twice in an iPad simulator CUA with an independent LibreDWG re-read and the original node hash unchanged.
- **已固定标签并保存设备包；已复用本地产物完成签名上传，未重新编译 App。** 独立回读确认 Apple VALID、未过期、现有 Floe QA 组关联和内部 IN_BETA_TESTING；2026-10-08 已加入现有 publictest1 并提交审核，正在等待 Apple 审核，尚未外部批准。引擎层 Office `.uno:` 编辑仅真机可验（准备时 `devicectl` 无真机），其他真实供应商效果未验；保存时的同引擎重解析是应用内门，LibreDWG 只是代表性产物的离线发布资格核对。**Immutable tag and recoverable device artifact retained; the local artifact was signed and uploaded without an App rebuild.** Independent readback confirms Apple VALID, unexpired, existing Floe QA membership and internal IN_BETA_TESTING. Build 265 was submitted to the existing publictest1 group on 2026-10-08 and is waiting for Apple review; external approval is pending. Engine-tier Office editing is device-only, other real providers remain unverified; the same-engine reparse is the in-app save gate while LibreDWG is only an offline release-qualification cross-check.
- [签名与内部验证 / Signing and internal verification](https://github.com/JiangNanGenius/floe-agent/actions/runs/37763059515) · [送审后独立回读 / Independent post-submission readback](https://github.com/JiangNanGenius/floe-agent/actions/runs/37766370762).
- [创作工具契约与能力表 / Tool contracts and capability table](FLOE_1_7_24_CREATIVE_TOOLS.md) · [更新说明 / Release notes](releases/notes/RELEASE_NOTES_1.7.24_BUILD_265.md)

## 1.7.23（264）内部可用，公测待审 / Internal available, external review pending

- 图片／视频统一工程、图层、时间线、AI 候选和 `media.project`，中英文手册已更新。Unified projects, layers, timeline, AI candidates and media.project; bilingual guides updated.
- Xcode 27 模拟器完整 App 编译通过，46 项模块测试及 19 项 App 定向测试通过；iPad 横竖屏、宽屏三栏、iPhone 窄屏、全屏、保存重开和系统“存储到文件”已实际检查。Full simulator App compile, 46 module and 19 focused App tests passed; rendered layouts, full screen, reopening and native Save to Files verified.
- 不可变标签 `v1.7.23` 固定源码 `7f23c5023257914c1e136400ecdd0659f06a0af4`；Xcode 27 设备 Release 构建通过，设备包和匹配符号已留存。已复用本地产物完成签名上传；Apple VALID、未过期、现有 Floe QA 关联和内部 IN_BETA_TESTING 已确认。2026-10-07 已加入现有 publictest1 并提交，正在等待审核，尚未外部批准。Immutable source/tag, device build and matching symbols are confirmed. The local artifact was signed and uploaded; VALID, unexpired status and Floe QA internal availability are confirmed. Submitted to existing publictest1 on 2026-10-07; waiting for review, not externally approved.
- [签名与内部验证 / Signing and internal verification](https://github.com/JiangNanGenius/floe-agent/actions/runs/37628290765) · [送审后独立回读 / Independent submission readback](https://github.com/JiangNanGenius/floe-agent/actions/runs/37630764926).
- 实际系统分屏拖动未能通过模拟器控制工具完成；真实设备流畅度、HDR 和付费生成未验收。OS split-window dragging could not be exercised through the simulator controller; physical performance, HDR and paid generation remain unverified.

[工作台说明 / Workbench guide](FLOE_MEDIA_WORKBENCH.md) · [验证记录 / Evidence](releases/notes/FLOE_1_7_23_MEDIA_WORKBENCH.md)

## 1.7.22（263）内部可用，公测待审 / Internal available, external review pending

- 浏览器接管交接、真实地址和全屏；大会话首批数据与时间线缓存；虚拟机启动合并、停止确认；终端与共享端口管理。Browser handoff, address/full screen, bounded history and cached timeline, coalesced VM startup, terminal and shared ports.
- 本地 Xcode 27 完整设备验证构建通过；模块 38 + 19 项、iPad 模拟器 45 项定向测试通过。最终源码 `0a847da5cf14fe5ee259056f0ac994b9dd9b9f4e` 的设备构建已通过，App／符号已留存并匹配 UUID；交接恢复 11 项通过，iPad 与 iPhone 浏览器 UI 已检查。Local Xcode 27 exact-source device build, 38 + 19 module cases, 45 focused iPad cases and 11 final handoff cases passed; matching App/symbol artifacts were retained and iPad/iPhone browser UI inspected.
- 已复用本地产物完成签名上传；Apple VALID、未过期、现有 Floe QA 关联及内部 IN_BETA_TESTING 已确认。2026-10-07 05:36 UTC，263 已加入现有 publictest1 并提交审核，正在等待 Apple 审核，尚未外部批准。[签名与内部验证](https://github.com/JiangNanGenius/floe-agent/actions/runs/37575259173) · [送审后独立回读](https://github.com/JiangNanGenius/floe-agent/actions/runs/37577274266)。Signing/upload reused the local artifact; VALID, unexpired status and existing Floe QA internal availability are confirmed. Build263 was submitted to existing publictest1 at05:36 UTC and is waiting for review; external approval remains pending.
- 1 万条合成消息的首批数据读取约 11 ms；这不是完整首屏历史版本对比，尚不能证明 40% 改善或峰值内存不回退。The 10k synthetic first data page took about 11 ms; this does not establish the 40% full-first-screen improvement or a peak-memory baseline comparison.

[更新说明 / Changes](releases/notes/RELEASE_NOTES_1.7.22_BUILD_263.md) · [端口说明 / Ports](FLOE_PORT_MANAGEMENT.md)

## 1.7.21（262）上一轮更新 / Previous update

- 不可变源码 / Immutable source: `v1.7.21` → `2bb37ca67a5d8ece5b3fd68e61069444eafdea58`，已合并 main / merged into main.
- Xcode 27 本地 Release 设备构建、27 项相关服务/终端测试及 iPad 运行窗口/全屏终端 UI 验证通过。Local Xcode 27 Release device build, 27 focused service/terminal tests and iPad run-sheet/full-screen terminal UI verification passed.
- 已复用本地产物完成签名上传。2026-10-06 21:13 UTC 独立回读确认 Apple VALID、未过期、现有 Floe QA 组关联及内部 IN_BETA_TESTING；内部可安装。publictest1 已于 2026-10-07 01:53 UTC 送审，正在等待 Apple 审核，尚未批准。Signing/upload reused the local artifact. Independent readback at 21:13 UTC confirmed VALID, unexpired, existing Floe QA membership and internal IN_BETA_TESTING. Internal installation is available; publictest1 was submitted on 2026-10-07 at 01:53 UTC and is waiting for Apple review; external approval is pending.
- [内部可用核验 / Internal availability](https://github.com/JiangNanGenius/floe-agent/actions/runs/37532263968) · [独立 Apple 回读 / Apple readback](https://github.com/JiangNanGenius/floe-agent/actions/runs/37531932664). 原签名运行的处理等待超时，未重复上传；之后独立核验通过。The original signing run timed out waiting for processing; later verification passed without another upload.
- [公测送审独立核验 / External submission verification](https://github.com/JiangNanGenius/floe-agent/actions/runs/37559293000): VALID、未过期、publictest1 已关联，WAITING_FOR_BETA_REVIEW；自动通知测试员已启用。VALID, unexpired, attached to publictest1 and waiting for beta review; automatic tester notification is enabled.
- 本轮按用户要求采用本地快速发布，未以完整云端矩阵作为门槛；真实 iPad 终端输入/换行及服务驻留仍待复测。This expedited local route does not claim a complete cloud matrix; physical iPad terminal input/wrapping and service persistence remain to be retested.

[更新说明 / Changes](releases/notes/RELEASE_NOTES_1.7.21_BUILD_262.md) · [本地证据 / Local evidence](releases/testflight/BUILD_262_LOCAL_VERIFICATION.md) · [快速发布流程 / Local release route](releases/testflight/LOCAL_BUILD_RELEASE.md)

## 上一轮已记录交付 / Previously recorded delivery

以下为各版本当时的状态，不表示本轮已完成。These are dated earlier-build records, not completion of the current update.

| 项目 / Item | 状态 / State | 证据 / Evidence |
| --- | --- | --- |
| 内部测试 / Internal beta | 1.7.19 (260), Apple VALID、未过期、Floe QA 已可用 / VALID, unexpired, available in Floe QA | [内部准备验证](https://github.com/JiangNanGenius/floe-agent/actions/runs/37436584073) |
| 公开测试 / External beta | Build 260 已加入 publictest1 并送审，正在等待审核 / submitted to publictest1, waiting for review | [送审记录](public-beta/build260/README.md) |
| 当前发布 / Current release | 1.7.19 (260), `0fbb7a191937fed37dbc2ada08c3d9d6921e3a91`; 完整 CI、签名上传和发布通过；标签不可变 / full CI, signed upload and release passed; immutable tag | [完整 CI](https://github.com/JiangNanGenius/floe-agent/actions/runs/37414808365) · [发布](https://github.com/JiangNanGenius/floe-agent/actions/runs/37424141658) |
| GitHub / Feather | GitHub prerelease 与 Feather 源已更新；Feather 使用未签名开发 IPA，需要用户自行签名 / prerelease and source updated; unsigned developer IPA requires signing | [预发布](https://github.com/JiangNanGenius/floe-agent/releases/tag/v1.7.19) · [Feather 发布](https://github.com/JiangNanGenius/floe-agent/actions/runs/37434428471) |
| 256–258 候选 / Earlier candidates | 测试受阻，未据此发布 / blocked by verification; not delivered | [稳定性修复](releases/repairs/FLOE_256_STABILITY.md) |
| 原生 Office / Native Office | 编译与部分工具链证据不替代 iPad 连续笔迹、原文件写回、保存重开 / device ink and writeback remain separate | [验收范围](OFFICE_FRONTEND_ACCEPTANCE.md) |

## 候选变更 / Candidate changes

- Linux 首次启动按任务选择性能；成功启动后恢复核心/内存配置；优先复用有效镜像。First-start workload selection, saved launch shape and verified image reuse.
- 工作区本地终端入口与明确的镜像安装提示。Local workspace terminal with visible image installation.
- Office 自由绘制入口默认图形修复。Office freehand entry fix.
- 本地模型提示压缩并保留工具契约。Bounded local prompt retaining required contracts.
- 工程图本地初次连接失败的一次恢复；已交付文档/编辑状态不重载。One initial local-preview recovery without reloading delivered editing state.

Build 260 已通过完整 CI、发布构建和签名上传。2026-10-06 08:30 UTC 的 Apple 验证显示 VALID、未过期、内部 IN_BETA_TESTING，已确认现有 Floe QA 组关联与双语测试说明。源码已合并 main，标签固定 `0fbb7a19`；可恢复设备产物已留存。外部 publictest1 已完成送审，正在等待审核，尚未批准。实体设备安装和 Office 连续笔迹验收仍待用户测试。

Build 260 passed full CI, release building and signed upload. Apple verification at 08:30 UTC on 2026-10-06 confirmed VALID, unexpired, internal IN_BETA_TESTING, existing Floe QA membership and bilingual test notes. Main is merged, the tag remains fixed at `0fbb7a19`, and a recoverable device artifact is retained. External publictest1 submission is complete and waiting for review, not approved. Physical installation and sustained Office ink acceptance remain unverified.

## 阅读顺序 / Reading order

1. [中文操作手册](USER_GUIDE.zh-CN.md) / [English manual](USER_GUIDE.md).
2. [文档索引](README.md) / [本次文档审计](DOCUMENTATION_REFRESH_20261005.md).
3. 专题文档说明实现和限制；其中带日期的构建结果只适用于原版本。Topic documents retain implementation detail; dated evidence applies to its recorded source.
4. [发布档案](releases/README.md)只作为逐版本证据。Release archives preserve original results.

发布完成需分别确认：构建、留存产物、签名上传、Apple VALID、目标测试组可用、外部审核。Build, retained artifact, signed upload, Apple processing, group availability and external approval are distinct gates. 官网文档上线不代表 App 候选发布。Website publication is separate from App release.

</details>
