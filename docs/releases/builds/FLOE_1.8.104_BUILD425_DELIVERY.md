# Floe Agent 1.8.104（425）交付

[中英文更新说明](../notes/RELEASE_NOTES_1.8.104_BUILD_425.md) · [TestFlight 测试重点](../testflight/TESTFLIGHT_1.8_WHATS_NEW_BUILD_425.json) · [工作台回归记录](../../FLOE_IOS_WORKBENCH_CLOSURE_20261215.zh-CN.md)

## TestFlight

2026-12-15 15:04 UTC 在 App Store Connect 回读，版本 1.8.104，构建号 425。Apple 仅有一次本版上传和一条外测审核记录。

| 渠道 | 结果 |
| --- | --- |
| [签名与上传](https://github.com/JiangNanGenius/floe-agent/actions/runs/49559370106) | 上传完成，Apple 处理为 `VALID`，构建未过期。 |
| 内部 Floe QA | 已核实构建与组的关联，状态 `IN_BETA_TESTING`，可安装。 |
| [外部 publictest1](https://testflight.apple.com/join/nz6qeT2J) | [送审任务](https://github.com/JiangNanGenius/floe-agent/actions/runs/49567290095)成功，已关联原有外测组，自动通知已开启。等待 Apple 审核，状态 `WAITING_FOR_BETA_REVIEW`。 |

## 源码与交付物

- [v1.8.104](https://github.com/JiangNanGenius/floe-agent/tree/v1.8.104) 冻结于 `bd1021ccb7a7992535b88813abaecbe861fd8bd5`，标签对象 `30b1c06255ee26961d0ae4179aa9bb0d1ac15cbf`。主线后续的 Android、Feather 与文档提交不改变该构建。
- 本地使用 Xcode 27.2（27B52）、iPhoneOS 27.2、arm64 Release。签名前核对主应用及四个扩展的版本和构建号、启动文件及符号。私有传输分八片核验，重组后按整包摘要校验。签名后本地复核代码签名、扩展、符号、主程序 UUID 和 Linux 启动文件。
- [发布任务](https://github.com/JiangNanGenius/floe-agent/actions/runs/49563058370)使用同一份设备构建。[GitHub Release](https://github.com/JiangNanGenius/floe-agent/releases/tag/v1.8.104) 与 [Feather](https://raw.githubusercontent.com/JiangNanGenius/floe-agent/refs/heads/main/feather.json) 已回读。完整下载的无签名 IPA 为 752,571,235 字节，SHA-256 为 `8184109bc355658e353ac87bdfcc709cccc0b9079a07f35df4fa6d230eb09e46`。包内版本、扩展及 Linux 启动文件核对通过。
- 工作台更新在 iPad 模拟器上累计通过 155 个不同用例，含 5 项界面测试。未做真机复验，未更改正式 App Store 提交。
