# Floe Agent 1.9.13（441）TestFlight

[发布说明](../notes/RELEASE_NOTES_1.9.13_BUILD_441.md) · [TestFlight 更新内容](../testflight/TESTFLIGHT_1.9_WHATS_NEW_BUILD_441.json) · [签名和上传](https://github.com/JiangNanGenius/floe-agent/actions/runs/51304180063)

2026-12-23 10:27 UTC 独立回读 App Store Connect。441 只有一条 COMPLETE 上传，构建 VALID，未过期。Floe QA 已关联，内部状态 IN_BETA_TESTING，可安装。中英文 TestFlight 文案一致。外部状态 READY_FOR_BETA_SUBMISSION，无外部组、无外部审核申请。未变更正式 App Store、GitHub Release 或 Feather。

2026-12-23 10:43 UTC 追加外测。沿用同一构建和[公测链接](https://testflight.apple.com/join/nz6qeT2J)，已将 441 加入 publictest1 并提交[外测审核说明](../../public-beta/build441/REVIEW_NOTES.txt)。10:45 UTC 再次回读 Apple，仍只有一条申请，状态 WAITING_FOR_REVIEW，构建 WAITING_FOR_BETA_REVIEW，尚未确认外测可安装。内部 Floe QA 保持可用，正式 App Store 审核未变更。

## 来源与检查

- 本地冻结标签 `v1.9.13` 指向 `9d3bf5da390765359de8228f383051afcbe534a7`。从 440 隔离纳入 `18bb9fb59` 的 iOS 远程任务、共享设备协议及测试，更新选择题设置、版本与双语说明。标签预检通过。签名使用同一份本地设备包，远端仅临时还原冻结源码进行核验，未推送主分支或产品标签。
- 本地 Xcode 27.3（27C47），iPhoneOS 27.3，arm64 Release。原生依赖检查首次遇到旧版 Python 缺少 hashlib.file_digest，切换到本机新版 Python 后通过。设备包主程序、4 个扩展与 19 份 DWARF 符号已检查。选择题设置的等待时长与帮助文案在 9 个本地化资源中一致，必答题逻辑不变。
- 固定 iPad mini 模拟器（iPadOS 27.2）的完整 Debug 应用通过 3 项界面测试，覆盖身份就绪、宽屏和 390 点宽布局、任务中心入口及设备同步与 iCloud 的独立开关。初次无签名运行缺少身份，全包签名在资源包处失败，直接修改主程序签名后启动失败，最终仅在模拟器链接时加入身份权限。保留语音模型后台更新和诊断采集告警。
- 隔离联调使用同一批应用目标文件、独立标识和无扩展测试包，预置配对并接入本机合成执行端。从未授权到仅开放指定项目，实际操作创建任务、回答问题、拒绝审批及取回文件，逐项仅执行一次。独立读取文件后撤权，界面和本地内容均已清除。首次联调未滚动到拒绝按钮，第二次遇到旧测试标记，第三次完整通过。
- 组件测试覆盖 12 对任务和 6 对网络样本。回环环境中执行端重启 20 轮最长 1.992 秒，执行端仍可直连时切换中心 20 轮最长 5.133 秒。另以模拟故障覆盖断点恢复、重启查回执和撤权后迟到数据。未覆盖手动配对、纯中继、跨公网、真实商业模型和实体设备。
- 传输遇到断线与超时，按分片重试并核对远端摘要。Apple 校验通过后上传一次。本地回读最终 IPA，严格验签通过，核对主程序 UUID、扩展、USB 驱动、CarPlay 语音权限、Linux 启动文件和 9 种语言的设置文案。未在实体设备安装。
- 合入本地主仓 `9513a261b`，核对 iOS 和共享模块与冻结源码一致。移除临时传输草稿、签名分支、逐段核对的 1,011 个传输和下载分片、隔离工作区及本次设备编译缓存。保留 441 签名包和恢复资料、440 回滚包及既有历史证据。清理时段系统盘可用空间净增约 9.1 GiB，外置盘净增约 4.3 GiB，包含并行工作和共享存储变化。
