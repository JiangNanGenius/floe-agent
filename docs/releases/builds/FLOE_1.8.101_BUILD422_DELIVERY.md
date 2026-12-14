# Floe Agent 1.8.101（422）交付

[本版更新](../notes/RELEASE_NOTES_1.8.101_BUILD_422.md)包括 Linux 图形、计算和视频检查，按环境安装软件组件，以及 H.264 和 HEVC 编解码衔接。

## 构建与渠道

- 冻结源码 `c0a489a77d46a87b80788604f7976770e125db72`，标签 `v1.8.101`，标签对象 `ea8e246764cd74f2d92693fcefbd82afc91004ed`。本地使用 Xcode 27.2（27B52）和 iPhoneOS 27.2 构建设备包。核对主 App 和四个扩展的版本、18 份符号、主程序 UUID、Linux 启动文件及离线加速工具包。
- [分发签名与上传](https://github.com/JiangNanGenius/floe-agent/actions/runs/49180988990)的包验证及上传步骤成功，最后的 Apple 状态轮询超时。Apple 接收时间为 2026-12-14 00:04 UTC。加密归档、签名和上传回执已独立核验，未重复上传。
- 2026-12-14 01:31 UTC 回读为 `PROCESSING`，尚未确认 Floe QA 可安装，尚未向 `publictest1` 提交外测。
- 后续[外测提交](https://github.com/JiangNanGenius/floe-agent/actions/runs/49202283543)已完成。2026-12-14 06:49 UTC 回读为 `VALID`、未过期、Floe QA 可安装，`publictest1` 为 `WAITING_FOR_BETA_REVIEW`。
- [GitHub Release](https://github.com/JiangNanGenius/floe-agent/releases/tag/v1.8.101)和[在线 Feather](https://raw.githubusercontent.com/JiangNanGenius/floe-agent/refs/heads/main/feather.json)指向同一份无签名包。已核对兼容字段、下载的 IPA 和包内资源。文件大小为 751,778,830 字节，SHA-256 为 `23432602982f7e1c472de5896df488bc0a76b812f0f909db22479738955c0a67`。 [发布记录](https://github.com/JiangNanGenius/floe-agent/actions/runs/49182712242)

## 验证范围

- 使用 XcodeGen 2.45.3 生成工程并确认无差异，执行 `stage_resident_fast_boot.py`、`bash FloeAgent/scripts/release_preflight.sh v1.8.101` 和 `xcodebuild -scheme FloeAgent -configuration Release -destination 'generic/platform=iOS' build`。
- 本地 `build-for-testing` 首次集成时测试引用了尚未编入的两个接口，源码合齐后重新编译通过。固定 iPad 模拟器 `test-without-building` 首轮 25 项通过 24 项。修正诊断页测试的窗口挂载后同组 4 项全过，检查截图并确认模拟器已关闭。25 项覆盖加速证据分类、软件组件、环境归属、启动进度、命令提示与工具箱入口。运行中仍出现 SwiftUI 后台线程发布警告。
- Debian ARM64 临时容器验证了离线加速工具 1.0-4 安装与重复安装。隔离已安装工具对缺失场景的影响后，命令分派 21 项通过。基础工具和五个科学 Python 包完成实际安装，开发、图形、音视频组仅测试安装预估。
- 图形探针在 ARM64 软件渲染测试环境验证像素回读、窗口呈现和缩放。Mac 的 VideoToolbox 验证 H.264 和 HEVC 各三帧硬件编码与解码。尚未验证 iPad 真机上的 Venus、GPU 计算、视频设备和组件安装。
- Mac ARM64 合成磁盘与工作区交替冷启动 6 次，跨启动文件回读通过。4 核 1 GiB 和 2 核 512 MiB 各 3 次，首命令中位数分别为 10.397 秒和 10.602 秒。未做同条件版本对比，未测 iPad 真机启动或长期稳定性。
