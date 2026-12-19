# Floe Agent 1.9.6（434）

[中英文说明](../notes/RELEASE_NOTES_1.9.6_BUILD_434.md) · [TestFlight 更新内容](../testflight/TESTFLIGHT_1.9_WHATS_NEW_BUILD_434.json) · [外测审核说明](../../public-beta/build434/REVIEW_NOTES.txt)

## 渠道回读

2026-12-19 17:48 UTC 核对 Apple。正式 App Store 版本 1.8.100（421）的审核保持不动。

| 渠道 | 结果 |
| --- | --- |
| [签名与上传](https://github.com/JiangNanGenius/floe-agent/actions/runs/50515878417) | 上传记录一条，状态为 `COMPLETE`。构建 `VALID`，未过期。 |
| 内部 Floe QA | 已关联，`IN_BETA_TESTING`，可安装。 |
| [外部 publictest1](https://testflight.apple.com/join/nz6qeT2J) | [送审任务](https://github.com/JiangNanGenius/floe-agent/actions/runs/50519303741)成功，Apple 返回 `WAITING_FOR_BETA_REVIEW`，等待外测审核。 |
| [GitHub Release](https://github.com/JiangNanGenius/floe-agent/releases/tag/v1.9.6) 和 [Feather](https://raw.githubusercontent.com/JiangNanGenius/floe-agent/refs/heads/main/feather.json) | [发布任务](https://github.com/JiangNanGenius/floe-agent/actions/runs/50517324732)成功。已下载并核对无签名 IPA，和在线索引一致。 |

## 同源构建

- [v1.9.6](https://github.com/JiangNanGenius/floe-agent/tree/v1.9.6) 冻结于 `29ced8644d4a48af5eb7b07eba753bd6ac75d135`，标签对象 `6fdcdbce2dc9196173068d8f58153d1c9fc0e2e0`。本地 Xcode 27.2（27B52）使用 iPhoneOS 27.2 构建 Release，校验主 App 和四个扩展版本、19 份 DWARF 调试符号、Linux 启动文件及加速工具包。
- 独立解包 TestFlight 签名产物，核对代码签名、主程序 UUID、驱动与宿主描述文件、四组 USB 厂商权限和 CarPlay 语音权限。未启用 CarPlay 导航。
- 公开 IPA 为 756874150 字节，SHA-256 为 `36f03d2a5a0a046eadb8f4784004de73324a4477069f0486b9bc9f4025e0fe73`。已核对包内版本、启动文件及驱动。安装公开 IPA 需要自行签名并具备相应权限。

## 本地验收

使用 Xcode 27.2（27B52）和固定的 iPadOS 27.2 模拟器分批运行 App 测试。下列结果来自不同层次的测试，界面操作、注册工具和模型对话分别记录。

- **聊天与 IDE** 普通任务通过注册工具创建文档，保留同名原文件。手动编辑、改名、重复提交相同调用后，文件中只出现一次助手修改。测试还覆盖父目录移动、工作区切换、写入冲突、原件与副本隔离，以及从文件重新导入。IDE 界面测试新建用电记录，输入 120 kWh，保存、关页重开并打开助手。
- **PCB** 从实际导出的 BOM 读取 R1、R2（各 10 kΩ）和 U1（LM358）。批量替换后，从工程文件重新导入并核对两个电阻均为 4.7 kΩ、板上三个封装以及离线模型数据。修复了同一封装定义的焊盘修改不能定位到实例的问题。
- **模型对话** 在模拟器 App 测试中通过隔离的模型连接和注册工具操作合成工程。CAD 拉伸草图，CAM 调整工序并计算和导出刀路，PCB 移动过孔，切片修改层高为 0.25 mm 并计算。四项均独立导入保存文件并核对结果。切片首次在只读检查的参数校验处停止，明确读取与修改的参数后，保留原校验重跑四项通过。没有用个人账号逐屏操作聊天界面。
- **恢复与交付** 回归测试覆盖单条草稿损坏、助手撤销时保留手动输入、画布选区失效、已删除视频片段、终端重连、传输队列达到 128 条、远端断线、权限、容量和条件写入回执丢失。视频主片段已删除时不再跳到其他字幕。
- **界面与设备** 浅色和深色横屏分别检查了新建任务中模型、思考强度及权限按钮，布局测试使用临时显示模型。Moonraker 与 OctoPrint 隔离服务共收到 75 个请求和 8 个上传，没有选择、排队或启动指令。未连接打印机、机床或 USB 实物。
