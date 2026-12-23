# Floe Agent 1.9.16（444）TestFlight 交付记录

[中英文发布说明](../notes/RELEASE_NOTES_1.9.16_BUILD_444.md) · [TestFlight 中英文内容](../testflight/TESTFLIGHT_1.9_WHATS_NEW_BUILD_444.json) · [签名与上传](https://github.com/JiangNanGenius/floe-agent/actions/runs/51432464493)

## 交付范围 / Delivery

- 本地标签 `v1.9.16` 固定在 `59d00c25b7525d5024ddb83eef071b55d2bdabb1`。工作台改动对应主线 `9d257a259`。Xcode 27.3（27C47），iPhoneOS 27.3。设备包和签名包都核对了主程序、扩展及内置帮助，保留恢复包和符号。
- 2026-12-23 21:03 UTC 回读 Apple，唯一上传为 `COMPLETE`，处理状态 `VALID`，未过期，内部 Floe QA 为 `IN_BETA_TESTING`。中英文测试说明与冻结文案一致。
- 已关联原外测组 publictest1，送审记录 1 条，提交后回读 `WAITING_FOR_BETA_REVIEW`。该记录不变更公开链接、名额或正式版审核。
- The same build reached Floe QA and was submitted once for publictest1. The external state at submission was `WAITING_FOR_BETA_REVIEW`. This release covers TestFlight only. The App Store submission for 1.9.15 (443) remains separate.

## 验收 / Verification

- 固定 iPad 模拟器（iPadOS 27.2）使用隔离工程。实际从 IDE 创建两页 PCB 原理图，改名后单页导出保留 002 编号，全部导出包含 001、002，保存重开并进入作品助手。首次探针误查 SVG 预览且未滚到文件，修正为检查可见的导出操作及完整文件列表。
- 23 项工程测试通过，覆盖建筑工程量同秒两次独立 CSV、GIS 重开与损坏检查、工程历史筛选与七次真实修订。首次测试暴露建筑导出目录问题，已修复。快照测试分别核对相同修订复用和不同修订轮换。
- 29 项应用宿主测试通过，覆盖原理图分图与助手导出、并发冲突和媒体导出失败等。消除测试目标重复链接后保留原强类型断言。电子工程模块 4 项、绘图和文本编辑参数化测试各 1 项通过。
- The focused checks used synthetic files, graphics and text. They included 58 tests and one iPad UI flow. They did not cover physical devices, production accounts, manufacturing or laboratory workflows.

## 留存 / Retention

核对签名与上传回执后清理临时传输、专用工作树和设备构建缓存，保留当前交付、回滚版本、符号、验收与失败证据。 / Verified recovery artifacts, symbols and test evidence are retained.
