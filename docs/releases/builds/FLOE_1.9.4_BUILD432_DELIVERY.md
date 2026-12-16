# Floe Agent 1.9.4（432）

[中英文说明](../notes/RELEASE_NOTES_1.9.4_BUILD_432.md) · [TestFlight 更新内容](../testflight/TESTFLIGHT_1.9_WHATS_NEW_BUILD_432.json) · [审核说明](../../public-beta/build432/REVIEW_NOTES.txt)

## 渠道回读

2026-12-16 19:37 UTC 查询 Apple，未改变正式 App Store 版本。

| 渠道 | 核验结果 |
| --- | --- |
| [签名和上传](https://github.com/JiangNanGenius/floe-agent/actions/runs/49881250978) | 上传记录仅一条，状态为 `COMPLETE`。构建 `VALID`，未过期。 |
| 内部 Floe QA | 已关联，状态为 `IN_BETA_TESTING`，可安装。 |
| [外部 publictest1](https://testflight.apple.com/join/nz6qeT2J) | [送审任务](https://github.com/JiangNanGenius/floe-agent/actions/runs/49886346471)完成，Apple 回读到一条审核记录，构建为 `WAITING_FOR_BETA_REVIEW`。尚未确认外部可安装。 |
| [GitHub Release](https://github.com/JiangNanGenius/floe-agent/releases/tag/v1.9.4) 和 [Feather](https://raw.githubusercontent.com/JiangNanGenius/floe-agent/refs/heads/main/feather.json) | [发布任务](https://github.com/JiangNanGenius/floe-agent/actions/runs/49883406920)完成。两处指向同一份无签名 IPA，已核对下载内容、大小、SHA-256 和来源。 |

## 源码与验证

- [v1.9.4](https://github.com/JiangNanGenius/floe-agent/tree/v1.9.4) 对应 `647c4c266ea774491de8221f6552ff711a3275a5`，标签对象 `fe2565bb6b9ac4ad70c333d680636d119a1fdd31`。430 因 FloeSlirp 对应源码说明仍指向 429 未通过预检。431 因驱动目录名未通过 Apple 上传前验证（90939）。两者均未上传构建。432 修正驱动目录名、宿主查找及打包校验。
- 本地 Xcode 27.2（27B52）和 iPhoneOS 27.2，执行 `release_preflight.sh v1.9.4` 和 `xcodebuild -scheme FloeAgent -configuration Release -sdk iphoneos -destination 'generic/platform=iOS' -jobs 6 build`。签名包通过 `codesign --verify --deep --strict`。已核对驱动嵌入路径、21 条接口规则、宿主和驱动描述文件、CarPlay 语音及 USB 通信权限，未启用 CarPlay 导航。
- 下载的无签名 IPA 为 756284826 字节，SHA-256 为 `f245c4f7ca7e40cd87ad9529e0dd4d6963464482ba439b95a615e8be56e22fe6`。已检查 Linux 启动资源与驱动文件。自行签名需相应权限。

## 验收范围

- 1.9 功能阶段覆盖 17 类工程及 Office、PDF、字体、手记的注册工具和内容回读。iPad 模拟器重点验证 IDE 游戏和 PCB 入口、无限画布创建、保存场景、演示及重开。保存测试覆盖改名移动、后台修改、版本冲突和副本恢复。未逐类穷举全部设备及存储组合。
- CAD、切片、CAM、PCB 使用真实模型经隔离测试通道调用注册工具并重读结果。外部模型服务鉴权失败，未验证应用内服务商对话。打印服务使用隔离的 Moonraker 和 OctoPrint 接口，未触发开打。CAM 限于预览、复核和导出。
- WebDAV 强 ETag 和云工作区条件写入已做本地测试，未部署云端升级。无法可靠校验版本的位置使用导入副本。USB 串口实物收发和拔插、车机音频、打印机实物接收与启动仍需真机验证。
