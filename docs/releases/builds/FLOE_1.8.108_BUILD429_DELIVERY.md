# Floe Agent 1.8.108（429）

[中英文说明](../notes/RELEASE_NOTES_1.8.108_BUILD_429.md) · [TestFlight 更新内容](../testflight/TESTFLIGHT_1.8_WHATS_NEW_BUILD_429.json) · [审核说明](../../public-beta/build429/REVIEW_NOTES.txt)

## 渠道回读

2026-12-16 05:09 UTC 查询 Apple。保留 427 和 428 的冻结标签，均未上传 Apple。本次没有改变正式 App Store 版本。

| 渠道 | 核验结果 |
| --- | --- |
| [签名和上传](https://github.com/JiangNanGenius/floe-agent/actions/runs/49713578254) | 签名、验证和上传成功。该任务等待 Apple 回读时超时，之后直接查询原上传记录，状态为 `COMPLETE`，构建 `VALID`，未过期。 |
| 内部 Floe QA | 对同一构建补齐双语说明和原有组的关联，独立回读 `IN_BETA_TESTING`，可安装。 |
| [外部 publictest1](https://testflight.apple.com/join/nz6qeT2J) | [送审任务](https://github.com/JiangNanGenius/floe-agent/actions/runs/49723878118)已完成。Apple 回读到 1 条审核记录，构建为 `WAITING_FOR_BETA_REVIEW`，尚未确认外部用户可安装 429。 |
| [GitHub Release](https://github.com/JiangNanGenius/floe-agent/releases/tag/v1.8.108) 和 [Feather](https://raw.githubusercontent.com/JiangNanGenius/floe-agent/refs/heads/main/feather.json) | [发布任务](https://github.com/JiangNanGenius/floe-agent/actions/runs/49715451083)使用同一份设备产物。在线版本、下载链接、文件大小和下载 SHA-256 一致。 |

## 源码与验证

- [v1.8.108](https://github.com/JiangNanGenius/floe-agent/tree/v1.8.108) 对应 `3912f96425d26219a4dd1f52a33e92f2cc8c38bf`，标签对象 `1fac2f5a1304ba122b5284fc65c900e113ef7706`。本地使用 Xcode 27.2（27B52）和 iPhoneOS 27.2，在独立检出中执行 `release_preflight.sh v1.8.108` 及 `xcodebuild -scheme FloeAgent -configuration Release -sdk iphoneos -destination 'generic/platform=iOS' build`。签名 IPA 及 4 个扩展已校验，49 个符号文件与来源匹配。下载的无签名 IPA 为 753055292 字节，SHA-256 为 `2c239790f6a967ebe96fbeaece2fa3b058e198f874fcd7d8a336ba491f6156c7`。
- 开发工作区使用同一台固定 iPad 模拟器，`build-for-testing` 和 `test-without-building`。27 项 XCTest 与 7 项 Swift Testing 通过，覆盖 PCB 双面图层、模型源色、元件库、工程读写、重开和冲突保护。实际 ESP32 STEP 网格读到 8 种源色。IDE 新建电路、退出、从文件树重开和在线选件、放置、查看三维两条 UI 流程通过。Xcode 在测试完成后收集附加诊断时报告找不到 simctl，已保留测试附件并另行核对关机状态。
- 电路、地图与思维导图使用各自原生工程文件。IDE 新建的其他工程可通过 `.floework` 文件携带内容与素材。14 类工程用新建样本分别完成两次重新导入，文档另测实际写回、从空间选择副本和外部冲突。已有 CAD 包仍按原路径打开，建筑交换包导入副本。未在两台实体设备间迁移，未逐个验收工作台的复杂项目和模型调用。STEP 与 IGES 颜色依赖源文件和导入器支持，无可读样式时使用基础材质。
- 继承 427 已验证的余额、元件镜像和 Linux 工具改动。未使用个人供应商账户核实余额。Linux 帧计数和诊断测试使用隔离样本及 ARM64 容器，M4 真机硬件解码、窗口与离屏渲染、GPU 计算仍需设备验收。
