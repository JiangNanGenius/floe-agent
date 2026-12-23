# Floe Agent 1.8.100（421）交付

[本版更新](../notes/RELEASE_NOTES_1.8.100_BUILD_421.md)覆盖 iPhone 工具箱与水平仪、共享 Linux 启动、3D 编辑器、切片与 CAM，以及化学和生物工作台。长工程名收在生物工作台侧栏内。

## 构建与渠道

- 源码 `ad00558629b9240cb76ab2f1bae225c559e06811`，冻结标签 `v1.8.100`，标签对象 `b52cd510cabb112a2a7f0064bdef2de58687f3d2`。本机使用 Xcode 27.2（27B52）和 iPhoneOS 27.2 编译 Release arm64 设备包，云端负责分发签名和上传。核对主 App、四个扩展、18 份符号、主程序 UUID 和 Linux 启动文件。 [签名与上传](https://github.com/JiangNanGenius/floe-agent/actions/runs/49066348618)
- Apple 回读为 `VALID`、未过期，Floe QA 可安装。421 已加入现有 `publictest1`，外测状态为 `WAITING_FOR_BETA_REVIEW`。已提交外测审核，尚未确认公开可安装。 [外测记录](https://github.com/JiangNanGenius/floe-agent/actions/runs/49068772045) · [公开入口](https://testflight.apple.com/join/nz6qeT2J)
- [GitHub 最新版](https://github.com/JiangNanGenius/floe-agent/releases/tag/v1.8.100)和[在线 Feather](https://raw.githubusercontent.com/JiangNanGenius/floe-agent/refs/heads/main/feather.json)均指向同一份无签名包，兼容字段一致。已下载并校验完整 IPA、扩展和启动文件。共 751686347 字节，SHA-256 为 `f7fb17b770af36bb0a40a9aa1d1171f540002b33599f58cd9fb250ed2192a27b`。 [发布回读](https://github.com/JiangNanGenius/floe-agent/actions/runs/49067897774)

## 验证范围

- 从冻结源码执行 `bash FloeAgent/scripts/release_preflight.sh v1.8.100`，按锁定的 XcodeGen 2.45.3 重生成工程，确认无差异。使用 `stage_resident_fast_boot.py` 核对启动资源后执行 `xcodebuild -scheme FloeAgent -configuration Release -destination 'generic/platform=iOS' build`。
- FloeAgent Debug 通过 `build-for-testing`，复用单台 iPad 模拟器运行 `test-without-building`，11 项全部通过。5 项覆盖 Linux 启动、并发等待、取消及提示，6 项覆盖工具箱、3D 命令、窄屏大字号、CAM 入口、化学工作台返回和生物长标题边界。日志仍有 SwiftUI 后台线程发布警告。测试结束的辅助诊断未找到 simctl，已用指定工具链复核结果包和关机状态。
- Mac ARM64 合成磁盘冷启动各三次。4 核 1 GiB 就绪和首命令中位数分别为 8.004 秒、8.506 秒，2 核 512 MiB 分别为 8.921 秒、9.322 秒。未在同一条件下做 420 速度对照。iPad 实机启动收益与 iPhone 实机转向待验证。

## App Store 正式发布

2026-12-23 11:52（北京时间），在 App Store Connect 核对 iOS 版本 1.8.100、构建 421 和手动发布状态后执行发布。Apple 已接受请求。11:53 再次回读，版本状态为 `READY_FOR_DISTRIBUTION`（`READY_FOR_SALE`），构建为 `VALID`。当时中国大陆、香港、美国和澳大利亚的公开查询仍返回 1.8.80。此次未修改 TestFlight 分发。
