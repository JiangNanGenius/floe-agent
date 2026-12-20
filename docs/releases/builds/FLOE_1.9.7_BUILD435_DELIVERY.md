# Floe Agent 1.9.7（435）

[中英文说明](../notes/RELEASE_NOTES_1.9.7_BUILD_435.md) · [TestFlight 更新内容](../testflight/TESTFLIGHT_1.9_WHATS_NEW_BUILD_435.json) · [外测审核说明](../../public-beta/build435/REVIEW_NOTES.txt)

## 渠道回读

2026-12-20 03:48 UTC 核对 Apple。未改动正式版 1.8.100（421）的审核。

| 渠道 | 结果 |
| --- | --- |
| [签名与上传](https://github.com/JiangNanGenius/floe-agent/actions/runs/50575138039) | 一条上传记录，状态为 `COMPLETE`。构建 `VALID`，未过期。 |
| 内部 Floe QA | 已关联，`IN_BETA_TESTING`，可安装。 |
| [外部 publictest1](https://testflight.apple.com/join/nz6qeT2J) | [送审任务](https://github.com/JiangNanGenius/floe-agent/actions/runs/50577268713)成功。Apple 返回 `WAITING_FOR_BETA_REVIEW`，仍在等外测审核。 |
| [GitHub Release](https://github.com/JiangNanGenius/floe-agent/releases/tag/v1.9.7) 和 [Feather](https://raw.githubusercontent.com/JiangNanGenius/floe-agent/refs/heads/main/feather.json) | [公开包发布任务](https://github.com/JiangNanGenius/floe-agent/actions/runs/50576211777)成功。已核对 latest、在线源及实际下载文件。 |

## 同源构建

- [v1.9.7](https://github.com/JiangNanGenius/floe-agent/tree/v1.9.7) 冻结于 `3f396493a5bf55d79a0616ac03bbd9d57ffe7605`，标签对象 `62027d02d6a5d86332d0f673f7df12d470f12b8f`。Xcode 27.2（27B52）和 iPhoneOS 27.2 本机 Release 构建。已执行 `release_preflight.sh v1.9.7`，核对主应用及扩展共 5 个目标、19 份调试符号。
- 独立检查 TestFlight 签名包的签名、主程序 UUID、USB 驱动、CarPlay 语音权限与 Linux 启动文件。未启用 CarPlay 导航，未做 USB 实物测试。
- 无签名 IPA 为 757693968 字节，SHA-256 为 `a99c7c369b78fe1b0a4dc9154f5c62d6be16e11e12a95ab6ffeeafc6accdf9b6`。需自行签名并具备相应权限。已确认驱动包含 21 条接口匹配配置。

## 本地验收

使用固定 iPadOS 27.2 模拟器，串行执行 `xcodebuild build-for-testing` 与按套件选择的 `test-without-building`。第一次综合测试出现失败，已保留原始结果并分批复测。下列批次有交集，不累加为独立用例总数。

- 7 组 52 项通过，覆盖 CAD 草图及实体导出、CAM 重新计算和重开后的工序差异、双盘修复和取件、129 MiB 工程历史、Office 写入与撤销中断、PDF 副本、IDE 工程迁移和冲突保护。
- 5 组 29 项通过，覆盖 PCB 生产检查、按引用恢复内嵌模型、多盘切片、跨盘回执和交付。另分批通过 ZIP 与 PDF 报告、聊天队列、终端输入、媒体重连和会议导出测试。
- 界面操作覆盖 IDE 新建文档、输入正文、关闭重开核对正文、进入作品助手，以及 PCB 检查页、交给助手和返回工程。Xcode 在测试结束收集模拟器诊断时提示找不到 simctl，测试断言通过，已单独导出检查页截图并确认模拟器关机。
- 四条真实模型对话均通过注册工具修改示例工程，测试随后通过注册工具检查交付包并独立重新导入工程。CAD、CAM 与切片产出正式文件。刻意保留缺项的 PCB 仅导出草稿，另用含元件和板框的工程检查正式生产文件。
- Moonraker 与 OctoPrint 隔离服务共收到 75 次本地请求、8 次上传，没有启动、选取或排队命令。未连接真实打印机或机床。
