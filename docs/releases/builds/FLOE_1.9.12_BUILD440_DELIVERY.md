# Floe Agent 1.9.12（440）内部 TestFlight

[发布说明](../notes/RELEASE_NOTES_1.9.12_BUILD_440.md) · [TestFlight 更新内容](../testflight/TESTFLIGHT_1.9_WHATS_NEW_BUILD_440.json) · [签名和上传](https://github.com/JiangNanGenius/floe-agent/actions/runs/51263027059)

2026-12-23 06:54 UTC 回读 App Store Connect。440 只有一条 COMPLETE 上传，构建 VALID，未过期。Floe QA 已关联，内部状态 IN_BETA_TESTING，可以安装。外部状态 READY_FOR_BETA_SUBMISSION，未关联 publictest1，没有外部审核申请。本次未变更正式 App Store、GitHub Release 或 Feather。

## 来源与检查

- [v1.9.12](https://github.com/JiangNanGenius/floe-agent/tree/v1.9.12) 对应 86c77631b6d5915fee7114ab676c063d737df80a。隔离工作区仅纳入本次 iOS 更新及发布文件。第一次生成工程时 Office 依赖仍在复制。准备完成后连续两次生成一致，原生依赖、启动文件和标签预检通过。
- 本地 Xcode 27.3（27C47），iPhoneOS 27.3，arm64 Release。核验主 App、4 个扩展、19 份 DWARF 文件。签名包回读通过，主程序 UUID 和符号一致，复核 USB 驱动、CarPlay 语音权限和 Linux 启动文件。
- 固定 iPadOS 27.2 模拟器分批检查。插件商店 63 个测试通过，联网获取 82 个精选条目，核验 4 个内置插件包。设置开关、侧栏、390 点宽窗口、活动页及商店刷新通过。窄屏测试先后遇到侧栏隐藏和自动化命中失败，调整窗口及行位置后复测通过。安装曾因空间不足中断，暂存并校验中间文件后恢复。保留模拟器诊断采集告警记录。
- 真实模型使用测试工程和注册工具，完成文件跟进、检测变化、继续处理及成果回读。授权由测试程序代答。完整界面多轮模型操作、配对 Mac 接续及硬件不在本轮实测范围。
- 逐段核对后移除临时传输草稿、签名分支和 1,009 个传输与下载分片。清理隔离工作区和本次设备编译缓存。保留本版签名包、恢复文件、符号、历史回滚及故障证据。清理时段系统盘可用空间净增约 9.1 GiB，外置盘净增约 13.5 GiB。
