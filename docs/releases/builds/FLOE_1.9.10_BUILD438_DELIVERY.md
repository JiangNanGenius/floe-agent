# Floe Agent 1.9.10（438）

[中英文说明](../notes/RELEASE_NOTES_1.9.10_BUILD_438.md) · [TestFlight 更新内容](../testflight/TESTFLIGHT_1.9_WHATS_NEW_BUILD_438.json) · [外测审核说明](../../public-beta/build438/REVIEW_NOTES.txt)

## 渠道回读

2026-12-21 05:56 UTC 回读 Apple。本轮没有更改正式版 1.8.100（421）的审核。

| 渠道 | 结果 |
| --- | --- |
| [签名与上传](https://github.com/JiangNanGenius/floe-agent/actions/runs/50733904201) | 一条 COMPLETE 上传记录，构建 VALID 且未过期。 |
| Floe QA | 已关联，IN_BETA_TESTING，可安装。 |
| [publictest1](https://testflight.apple.com/join/nz6qeT2J) | [外测送审流程](https://github.com/JiangNanGenius/floe-agent/actions/runs/50738728248)成功。有一条 WAITING_FOR_REVIEW 申请，构建为 WAITING_FOR_BETA_REVIEW，尚待 Apple 审核。 |
| [GitHub Release](https://github.com/JiangNanGenius/floe-agent/releases/tag/v1.9.10) 和 [Feather](https://raw.githubusercontent.com/JiangNanGenius/floe-agent/refs/heads/main/feather.json) | [公开发布流程](https://github.com/JiangNanGenius/floe-agent/actions/runs/50735230603)成功。核对了最新稳定版、在线源、实际下载文件、校验文件、来源和驱动。 |

## 构建和包验证

- [v1.9.10](https://github.com/JiangNanGenius/floe-agent/tree/v1.9.10) 冻结于 `ac746f1f4353fff2817ee43ab0e4acbe62c015af`。隔离目录初次生成工程缺少 XcodeGen 设置模板，改用完整工具目录后重新生成无差异。标签预检通过。本地 Xcode 27.3（27C47）、iPhoneOS 27.3 构建 Release 设备包。
- 内外 TestFlight 使用同一个 Apple 构建。公开包来自同一次本地构建。核对主应用、4 个扩展和 19 份调试符号。下载加密签名产物和回执，核验代码签名、主程序 UUID、USB 驱动和宿主描述文件、CarPlay 语音权限与 Linux 启动文件。
- 无签名 IPA 共 759787084 字节，SHA-256 为 `0c610be2b9a7f23a6ee5d82761e6b9f4e48c17f0dc9c4a5022b09f9e4386dc2f`。含 21 条 USB 接口匹配配置。自行安装需要相应的签名和权限。

## 分批验收与边界

- 审批与授权 36 项、运行时 28 项、工作区 76 项通过。覆盖 500 次移动的审批判断，以及创建 500 个文件、批量删除、重新实例化服务后恢复并逐一核对。
- 固定 iPadOS 27.2 模拟器上，首批应用与界面测试 36 项中 34 项首次通过。作品助手操作范围和窄屏余额单击两项修正后分别复测通过。窄屏使用 280 点宽输入栏和本地余额数据。测试曾记录语音模型状态发布线程警告。
- 手记数据库测试复现暂停期间读取文档、最近访问记录的事务中断，恢复后读回原记录。6 项进程与空间刷新测试通过。界面测试首次因按钮在首屏下方未能点击，补充滚动后，连续两次切回前台并打开「成果与工程」通过。
- 未对真实余额账户、真实远端写入、实体手机或 USB 硬件做验收。Mac 应用未在本轮发布。
- 已删除临时传输草稿并复查列表，移除临时签名分支、构建工作树和可再生成的设备构建缓存。逐段比对后清除 437、438 的重复传输分片，保留可恢复包、符号、签名回执和失败证据。
