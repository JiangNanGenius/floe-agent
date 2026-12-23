# Floe Agent 1.9.14（442）内部 TestFlight

[发布说明](../notes/RELEASE_NOTES_1.9.14_BUILD_442.md) · [中英文更新内容](../testflight/TESTFLIGHT_1.9_WHATS_NEW_BUILD_442.json) · [签名与上传](https://github.com/JiangNanGenius/floe-agent/actions/runs/51391451293)

2026-12-23 17:42 UTC 独立回读 App Store Connect。仅一条 COMPLETE 上传，构建 VALID，未过期，Floe QA 为内部组，状态 IN_BETA_TESTING。更新内容两种语言均与冻结稿一致。

2026-12-23 17:47 UTC 再次回读。原构建已关联既有 publictest1 组，外测审核申请一条，状态为 `WAITING_FOR_BETA_REVIEW`。沿用原公开链接和测试范围，保留 441 的审核说明并补充 442 操作步骤。未改正式审核、GitHub Release 或 Feather。

## 来源与验证

- 本地标签 `v1.9.14` 指向 `eb925d8aa19808aefa96c78cbaf381bc537ec9d4`。从 441 隔离纳入 `f620c2c9d` 的 iOS 应用与共享设备代码、助理管理与独立记忆、项目跟进和九语帮助。后续工具箱与普通 Agent 配置操作不在此包中。
- Xcode 27.3（27C47）、iPhoneOS 27.3。本地设备 Release 构建和预检通过，主程序与 4 个扩展、19 个符号文件、Linux 启动资源和恢复包已核对。沿用隔离签名和上传流程，取回签名包逐项复核签名、主机和 USB 驱动权限、语音权限及符号对应关系。签名前后均逐字节核对帮助 1.5.1 的 110 份文件。
- 固定 iPad 模拟器使用隔离测试身份。合成项目与 Mac 执行端联调覆盖授权分层、报价草稿取回、暂停、恢复、冷启动、停止和撤权。独立验证助理记忆管理。普通聊天首轮即时读取输入框为空，改为等待界面更新后，两次后台返回、继续输入与冷启动后核对全文通过。启动语音模型主线程告警保留跟踪。未操作用户真机。
- 首次本地签名复核缺少描述文件引用，补齐既有引用后原包通过。已移除临时传输草稿及分支、逐字节核对的 1,011 个传输文件、隔离工作树及专用设备编译缓存。保留签名恢复材料、符号、失败证据、441 回滚包和已有历史记录。期间外置盘可用空间净增约 5.7 GiB，系统盘净增约 9.7 GiB，包含并行工作与共享存储变化。

## Internal testing

Build 442 is available to Floe QA. The signed archive and the two localized TestFlight notes were checked independently. Build 442 was submitted to publictest1 and is waiting for beta review. No store release or public download was made.
