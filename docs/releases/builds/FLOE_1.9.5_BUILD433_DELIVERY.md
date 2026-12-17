# Floe Agent 1.9.5（433）

[中英文说明](../notes/RELEASE_NOTES_1.9.5_BUILD_433.md) · [TestFlight 更新内容](../testflight/TESTFLIGHT_1.9_WHATS_NEW_BUILD_433.json) · [审核说明](../../public-beta/build433/REVIEW_NOTES.txt)

## 渠道回读

2026-12-17 02:35 UTC 查询 Apple。本次未变更正式 App Store 版本。

| 渠道 | 核验结果 |
| --- | --- |
| [签名和上传](https://github.com/JiangNanGenius/floe-agent/actions/runs/49954906871) | 唯一上传记录为 `COMPLETE`。构建 `VALID`，未过期。 |
| 内部 Floe QA | 已关联，状态为 `IN_BETA_TESTING`，可安装。 |
| [外部 publictest1](https://testflight.apple.com/join/nz6qeT2J) | [送审任务](https://github.com/JiangNanGenius/floe-agent/actions/runs/49960307241)已完成。等待 Apple 外测审核（`WAITING_FOR_BETA_REVIEW`）。尚未确认外部可安装。 |
| [GitHub Release](https://github.com/JiangNanGenius/floe-agent/releases/tag/v1.9.5) 和 [Feather](https://raw.githubusercontent.com/JiangNanGenius/floe-agent/refs/heads/main/feather.json) | [发布任务](https://github.com/JiangNanGenius/floe-agent/actions/runs/49956884946)完成。已核对在线版本、来源、链接、下载大小和 SHA-256。 |

## 构建与测试

- [v1.9.5](https://github.com/JiangNanGenius/floe-agent/tree/v1.9.5) 对应 `85c42ea396c2981c801ba20b6f549d4ccc8ec518`，标签对象 `f7110cf42fff24b082ab35297080a46a47c7c47c`。本地 Xcode 27.2（27B52）、iPhoneOS 27.2，运行 `release_preflight.sh v1.9.5` 和 `xcodebuild -scheme FloeAgent -configuration Release -sdk iphoneos -destination 'generic/platform=iOS' -jobs 6 build`。签名包检查覆盖主应用、4 个扩展、DriverKit、USB 通信与 CarPlay 语音权限。
- GitHub 下载的无签名 IPA 为 756289537 字节，SHA-256 为 `1bc359e286a9cce3eee27456a36f83510d45d24c9d79b306122e1201747efde7`。自行签名需相应权限。
- iPad 模拟器通过新建任务的多行输入、展开和草稿保留界面测试。模拟器未配置外部模型账号。输入栏与串口共 37 项针对性测试通过，包含短名称与长名称布局、设备筛选、双向收发、Modbus 和 PL2303 识别。首次模拟拔插时断开后监听停止，修复后原用例通过。串口使用模拟设备，未接实物。
