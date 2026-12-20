# Floe Agent 1.9.8（436）

[中英文说明](../notes/RELEASE_NOTES_1.9.8_BUILD_436.md) · [TestFlight 更新内容](../testflight/TESTFLIGHT_1.9_WHATS_NEW_BUILD_436.json) · [外测审核说明](../../public-beta/build436/REVIEW_NOTES.txt)

## 渠道回读

2026-12-20 09:53 UTC 核对 Apple。未改动正式版 1.8.100（421）的审核。

| 渠道 | 结果 |
| --- | --- |
| [签名与上传](https://github.com/JiangNanGenius/floe-agent/actions/runs/50605651475) | 一条上传记录，状态为 `COMPLETE`。构建 `VALID`，未过期。 |
| 内部 Floe QA | 已关联，`IN_BETA_TESTING`，可安装。 |
| [外部 publictest1](https://testflight.apple.com/join/nz6qeT2J) | [送审任务](https://github.com/JiangNanGenius/floe-agent/actions/runs/50609834494)成功。Apple 返回 `WAITING_FOR_BETA_REVIEW`，正在等待外测审核。 |
| [GitHub Release](https://github.com/JiangNanGenius/floe-agent/releases/tag/v1.9.8) 和 [Feather](https://raw.githubusercontent.com/JiangNanGenius/floe-agent/refs/heads/main/feather.json) | [发布任务](https://github.com/JiangNanGenius/floe-agent/actions/runs/50606882510)成功。已核对最新稳定版、在线源及下载文件。 |

## 同源构建

- [v1.9.8](https://github.com/JiangNanGenius/floe-agent/tree/v1.9.8) 冻结于 `818e9c024ffd62bf82d381705258e694faebeca2`，标签对象 `a321f784d05a920aee31734a214d7129d2a37935`。已运行 `release_preflight.sh v1.9.8`。本机 Xcode 27.2（27B52）、iPhoneOS 27.2，使用 `xcodebuild -scheme FloeAgent -configuration Release -sdk iphoneos` 构建设备包，核对主应用、4 个扩展和 19 份调试符号。
- 独立核对 TestFlight 签名包、主程序 UUID、USB 驱动、CarPlay 语音权限及 Linux 启动文件。没有启用 CarPlay 导航。
- 公开无签名 IPA 共 758268351 字节，SHA-256 为 `c53c5b5b716921853c67e8be8002c26d1cf2e1d86e0302d13bc2d6379d739026`，需要自行签名及相应权限。首次使用固定下载节点时传输缓慢，已停止该次下载，换用系统解析的 GitHub 下载地址完成整包校验。包内有 21 条 USB 接口匹配配置。

## 本地验收

使用固定 iPadOS 27.2 模拟器，串行运行 `xcodebuild build-for-testing` 和按套件选择的 `test-without-building`。分批测试有重叠，未累计为独立用例总数。

- 6 组 92 项复测通过。覆盖余额展示、单行滚动、长回答继续、交付定位、PCB 生产检查、任务分组和成果导入。修复了状态记录混合字段、连续截断拼接及 PCB 板卡与原理图定位问题，补齐测试所需的工程和账户数据。另有历史轮换、快照独立恢复、旧包读取、工作区冲突与交付文件校验等套件通过。
- 界面测试覆盖 320 点宽输入区滑至末尾、按钮内读取示例余额、展开和收起明细、回滑，以及横屏、大字号旋转和语音输入草稿。文档在 IDE 编辑关闭后重开，核对正文并进入助手。PCB 从 IDE 进入检查、复查、交给助手并返回。保留首次失败记录，修正冷启动点按与长列表滚动。复看截图发现复查会同时弹出保留版本对话框，已分离按钮并用新增断言和截图复核。
- CAD、CAM、切片和 PCB 各通过一次真实模型对话，调用注册工具修改工程，独立回读并重新导入。前三项生成正式交付包，故意留有缺项的 PCB 只生成草稿。Moonraker 和 OctoPrint 隔离服务共记录 75 次请求和 8 次上传，无开打、选取或排队命令。
- 窄屏和金额使用模拟器及示例账户，未在实体 iPhone 或真实计费账户上验收。未连接实体打印机、机床或 USB 串口。
