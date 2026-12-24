# Floe Agent 1.9.17（445）TestFlight 交付记录

[中英文发布说明](../notes/RELEASE_NOTES_1.9.17_BUILD_445.md) · [TestFlight 中英文内容](../testflight/TESTFLIGHT_1.9_WHATS_NEW_BUILD_445.json) · [签名与上传](https://github.com/JiangNanGenius/floe-agent/actions/runs/51498822197)

## 交付范围 / Delivery

- 本地标签 `v1.9.17` 固定在 `6037becd608ac29d1901ba561fe1810295cd320b`。配置同步、聊天与启动修复对应主线 `661fe2c02`、`ecd4c0812` 和 `57e3ad067`。Xcode 27.3（27C47），iPhoneOS 27.3。设备包和签名包都核对了主程序、扩展及内置帮助，保留恢复包和符号。
- 2026-12-24 03:46 UTC 回读 Apple，唯一上传为 `COMPLETE`，处理状态 `VALID`，未过期，内部 Floe QA 为 `IN_BETA_TESTING`。中英文测试说明与冻结文案一致。
- 2026-12-24 03:52 UTC 已关联原外测组 publictest1，送审记录 1 条，提交后回读 `WAITING_FOR_BETA_REVIEW`。该记录不变更公开链接、名额或正式版审核。
- The same build reached Floe QA and was submitted once for publictest1. The external state at submission was `WAITING_FOR_BETA_REVIEW`. This release covers TestFlight only. The App Store submission for 1.9.15 (443) remains on manual release hold.

## 验收 / Verification

- 从签名包读取主程序和描述文件，445 使用与 421、444 一致的生产 CloudKit 容器，推送环境及后台远程通知配置匹配。签名一致只证明配置，不代表已通过真实账户往返测试。

- 固定 iPad 模拟器使用隔离标识和合成数据。可复现旧语音识别设置被错误迁移、损坏偏好影响整轮导入，以及未准备的同步引擎在返回前台时报错。保留原始失败记录。最终应用宿主 84 项通过，无跳过或运行时警告。覆盖旧库、两套独立存储的双向修改、删除标记、冲突、断网重试、暂停、重启，以及语音下载标记的恢复。
- 设置页实测重试读取、重新启动和回到前台。聊天实测软键盘、拖动、点按、选字、查找与草稿保留。首次空白处定位误触新建任务，校正后通过。另测长会话，键盘收起前后同一行的纵坐标均为 422.75。
- 以上使用 iPadOS 27.2 模拟器。两端回放使用隔离数据库和 CloudKit 记录，未连接真实 iCloud。待在同一测试账户的两台设备上核对外观往返、离线重连和重启。正式发布继续暂停。
- The app-hosted suite passed 84 checks. Simulator checks covered sync recovery, keyboard dismissal, reading position and draft retention. Isolated stores exercised local CloudKit record handling. Live two-device iCloud sync remains unverified. No App Store release was made.

## 留存 / Retention

核对签名与上传回执后清理临时传输、专用工作树和设备构建缓存，保留当前交付、回滚版本、符号、验收与失败证据。 / Verified recovery artifacts, symbols and test evidence are retained.
