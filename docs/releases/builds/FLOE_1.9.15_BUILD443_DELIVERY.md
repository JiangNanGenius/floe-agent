# Floe Agent 1.9.15（443）交付记录

[中英文发布说明](../notes/RELEASE_NOTES_1.9.15_BUILD_443.md) · [TestFlight 更新内容](../testflight/TESTFLIGHT_1.9_WHATS_NEW_BUILD_443.json) · [签名与上传](https://github.com/JiangNanGenius/floe-agent/actions/runs/51410402570)

## 渠道回读

- 2026-12-23 19:12 UTC 核实 Apple 仅一条 COMPLETE 上传。构建 VALID，内部组 Floe QA 可安装，状态 IN_BETA_TESTING，至 2027-03-23 19:01 UTC 有效。简中和英文测试说明均与冻结版本一致。
- publictest1 已关联同一构建，外测提交一条，提交后状态 `WAITING_FOR_BETA_REVIEW`。沿用现有测试组与链接设置。
- 2026-12-23 19:15 UTC 提交 App Store 审核，版本状态 `WAITING_FOR_REVIEW`，人工发布。此次提交仅含 iOS 1.9.15（443）。中英更新内容覆盖从 421 起的变化，沿用原有商店截图与预览。未更新 GitHub Release 或 Feather。

## 构建与验收

- 本地冻结标签 `v1.9.15` 对应 `eb3e3f48a20f573eaf0c152461732e3147071415`。核对 `3135da091` 和主仓 `475adce90` 的 iOS 与设备共享代码。设备 Release 使用 Xcode 27.3（27C47）与 iPhoneOS 27.3。预检、主程序与四个常规扩展、USB 驱动、19 个符号文件、Linux 启动资源、签名及描述文件通过核对。签名包内九语帮助 1.5.1 共 110 个文件与源码一致。
- 固定 iPad 模拟器使用独立测试身份。二维码首次生成时曾受键盘收起影响，修复后导出 PNG，经 Vision 解码与输入一致。覆盖计算带入换算、中文 JSON、编码转换、文件选择入口，以及中英文、宽窄布局下的设备联动 Beta 和助理管理。未使用用户文件。
- PCB 从 IDE 新建、增加图页、改名、切换、保存重开与进入交付。定向测试覆盖跨页端口改名及撤销、两页 SVG 导出回读、CAD 变量依赖、单盘重切片、CAM 工序重排与重算、作品归属与重复执行保护。首轮设置测试覆盖了共用工具注册表，导致后续普通聊天用例失败。隔离测试注册后保持生产校验，同序 48 项通过。
- 本机智能体设置使用合成密钥和模拟服务。明确移除本机密钥保留服务与模型，专用输入独立于会话草稿。主动写进普通消息的内容可能发给当前模型。未使用生产账户、用户真机、打印机、机床、车机或串口实物。
- 本地打包脚本漏写两份恢复文件的校验清单，已从原始字节补算 SHA-256 并复查，未重新打包。传输一片超时后重试通过。回收私有传输草稿、分片、临时签名引用、隔离工作树与专用设备构建缓存。保留签名包、符号、回滚及验证记录。清理期间外置盘、系统盘可用空间分别变化 +6.2 GiB、+9.1 GiB，包含并发与共享存储影响。

## Distribution

The same iOS build is available to Floe QA and was submitted for publictest1 beta review and App Store review. At readback the external beta state was `WAITING_FOR_BETA_REVIEW` and the App Store version state was `WAITING_FOR_REVIEW`. Release is manual. Focused simulator tests used an isolated identity, synthetic credentials and no physical devices.
