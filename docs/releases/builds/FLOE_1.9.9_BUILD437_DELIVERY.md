# Floe Agent 1.9.9（437）

[中英文说明](../notes/RELEASE_NOTES_1.9.9_BUILD_437.md) · [TestFlight 更新内容](../testflight/TESTFLIGHT_1.9_WHATS_NEW_BUILD_437.json) · [外测审核说明](../../public-beta/build437/REVIEW_NOTES.txt)

## 发布回读

2026-12-20 17:12 UTC 回读 Apple。正式版 1.8.100（421）的审核未改动。

| 渠道 | 结果 |
| --- | --- |
| [签名和上传](https://github.com/JiangNanGenius/floe-agent/actions/runs/50650718242) | 一条上传记录，状态为 COMPLETE。构建 VALID，未过期。 |
| 内部 Floe QA | 已关联，IN_BETA_TESTING，可安装。 |
| [外部 publictest1](https://testflight.apple.com/join/nz6qeT2J) | [送审成功](https://github.com/JiangNanGenius/floe-agent/actions/runs/50654899642)，有一条 WAITING_FOR_REVIEW 申请。构建状态为 WAITING_FOR_BETA_REVIEW，等待外测审核。 |
| [GitHub Release](https://github.com/JiangNanGenius/floe-agent/releases/tag/v1.9.9) 和 [Feather](https://raw.githubusercontent.com/JiangNanGenius/floe-agent/refs/heads/main/feather.json) | [发布成功](https://github.com/JiangNanGenius/floe-agent/actions/runs/50652215402)，已核对最新稳定版、在线源、下载文件及包内资源。 |

[首次外测流程](https://github.com/JiangNanGenius/floe-agent/actions/runs/50654674723)将描述生成报价草稿的英文单词 draft 判为未定稿标记。Apple 回读无外测申请。单独[调整审核说明](https://github.com/JiangNanGenius/floe-agent/commit/f35481cc6a7dc0fdd473fc55556261f81421d26f)并复核中英文文案后送审，沿用原构建。

## 冻结构建

- [v1.9.9](https://github.com/JiangNanGenius/floe-agent/tree/v1.9.9) 对应 `13317834d1cde47895c5f1a7f7d0c05d73a05863`。本地 Xcode 27.3（27C47）、iPhoneOS 27.3，标签预检与 Release 设备构建通过。核对了主应用、4 个扩展和 19 份调试符号。
- 下载并核对加密签名产物和回执，检查主程序 UUID、USB 驱动与宿主描述文件、CarPlay 语音权限及 Linux 启动文件。未启用导航权限。
- 公开无签名 IPA 共 759675286 字节，SHA-256 为 `6c2864d67a6ee1258565b60e4084256697c62aeeea070fcbedfdd6abae9033a6`。包含 21 条 USB 接口匹配配置，使用时需要自行签名并具备对应权限。

## 分批验收

- 在固定 iPadOS 27.2 模拟器上使用 build-for-testing 和 test-without-building 串行运行。主动助理在设置中默认关闭，启用后能打开，关闭后重启仍隐藏。聊天成果导入的 10 项测试通过。助理组件的 21 项测试覆盖授权、改名、撤回、重复请求、报价复算及日程部分失败恢复。
- 保留了并行调度卡住和旧提示词测试失败的记录。修正子任务并发名额的获取时机，将工具指引检查放到实际请求阶段。调度、运行约束和规划测试在模拟器上通过。没有据此推算真实请求的延迟或用量收益。
- CAD 两个副本共用基线，独立修改可合并，同一特征竞争时等待选择。修复版本时间解析和旧格式副本的版本存储升级。打印用例先关联再修改尺寸，检查普通修复不替换几何、明确同步后重新切片。5 项副本测试通过，含同版本 ZIP 和 PDF 取回、PCB 内嵌模型与阻断正式交付。
- CAD、CAM、切片、PCB 真实模型对话各一次，调用注册工具，保存后回读文件并重新导入。PCB 缺项样例保留草稿。隔离的 Moonraker 和 OctoPrint 服务收到 75 次请求及 8 次上传，没有开打、选取或排队操作。
- 配对草稿通过两种寻址方式的本机双端 Iroh 测试，覆盖离线处理、重复取回与撤权。电脑接续范围为项目授权的报价草稿，需支持该功能的 Mac 版本。本轮未发布 Mac 客户端，未用实体手机与 Mac 跨设备验收。日历与提醒使用组件用例，未写入真实系统日历。未操作实体打印机、机床或 USB 设备。
