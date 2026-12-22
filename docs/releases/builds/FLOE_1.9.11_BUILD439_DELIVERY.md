# Floe Agent 1.9.11（439）

[中英文说明](../notes/RELEASE_NOTES_1.9.11_BUILD_439.md) · [TestFlight 更新内容](../testflight/TESTFLIGHT_1.9_WHATS_NEW_BUILD_439.json) · [外测审核说明](../../public-beta/build439/REVIEW_NOTES.txt)

## 渠道回读

2026-12-22 07:17 UTC 回读 Apple。本轮没有操作正式 App Store 审核。

| 渠道 | 结果 |
| --- | --- |
| [签名与上传](https://github.com/JiangNanGenius/floe-agent/actions/runs/50991705397) | 一条 COMPLETE 上传，构建 VALID 且未过期。 |
| Floe QA | 已关联，IN_BETA_TESTING，可安装。 |
| [publictest1](https://testflight.apple.com/join/nz6qeT2J) | [外测流程](https://github.com/JiangNanGenius/floe-agent/actions/runs/50998068983) 成功。已有一条 WAITING_FOR_REVIEW 申请，构建为 WAITING_FOR_BETA_REVIEW，等待 Apple 审核。 |
| [GitHub Release](https://github.com/JiangNanGenius/floe-agent/releases/tag/v1.9.11) 和 [Feather](https://raw.githubusercontent.com/JiangNanGenius/floe-agent/refs/heads/main/feather.json) | [发布流程](https://github.com/JiangNanGenius/floe-agent/actions/runs/50993643100)成功。已比对 latest、来源、在线订阅、实际下载包和校验文件。 |

## 构建与核验

- [v1.9.11](https://github.com/JiangNanGenius/floe-agent/tree/v1.9.11) 冻结于 `929b3b285963ee48d42884e6b0d6570144ac408c`。本地 Xcode 27.3（27C47）、iPhoneOS 27.3。工程再生成一致。初次暂存 Linux 启动文件时系统 Python 缺少 file_digest，切换本机新版 Python 后校验及标签预检通过。
- 设备 Release 构建核对主 App、4 个扩展和 19 份调试符号。内外 TestFlight 复用同一构建。复核签名包和主程序 UUID、驱动与宿主权限、CarPlay 语音授权及 Linux 启动文件。
- 公开无签名 IPA 为 760,022,164 字节，SHA-256 为 `720420ef7afcb0448dedb928ff891fdfd417ee77b218b575539eec035c85e79a`。发布检查脚本回读 arm64 设备包和附带文件，另检 USB 驱动。

## 分批验收与边界

- 固定 iPadOS 27.2 模拟器，按用例去重共 65 项。首批 61 项中有 9 项失败。第二批 64 项中有 3 项失败。最后定向复测 37 项通过。每个用例最后一次结果均通过。修正了测试缺少授权、重复工具调用 ID、CAM 工序上限样本、CAD 预览总数和行数限制，保留错误日志。CAD 新测试编译中还修正了断言说明类型和主线程隔离。
- IDE 界面从文件进入，新建电路工程、加页、改名、切换、保存、关闭标签、重开并进入检查与交付。另有组件测试覆盖端口配对、改名、撤销、信号隔离及按页定位。
- 使用 k3.1-pro 对合成工程调用实际注册工具，独立检查保存文件并重新导入。CAD 拉伸为实体，切片修改层高并按指定盘生成结果。CAM 改名后重算、导出刀路，曾拒绝一次格式错误的参数，改用完整 JSON 示例后复测通过。PCB 保留第三页同名本地信号，改名子图、补齐 PWM 端口、移动过孔并复查。该样板工程按草稿检查，不作为投产证明。
- [主动助理、任务和聊天专项](../../FLOE_IOS_POST_438_ASSISTANT.zh-CN.md) 已分批验收。模拟器运行中有后台线程发布状态警告。本轮不包括实物打印、机床、USB、CarPlay 或用户真机验收。

## 清理

- 首次离线复核缺少对照描述文件，接回本机原件后核验通过。私有传输草稿已删除并复查列表。移除临时签名分支、独立构建工作树和设备构建缓存。清理前将传输与下载分片逐段同完整文件比较。
- 保留本版与上一版回滚包、独有符号、签名与失败证据。核对 432 至 437 公开下载副本对应的线上来源、包标识、版本、字节数和 SHA-256 后，移除这六份重复的本地无签名 IPA，保留 GitHub 发布。
