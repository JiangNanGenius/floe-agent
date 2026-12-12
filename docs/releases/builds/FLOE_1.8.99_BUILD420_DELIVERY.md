# Floe Agent 1.8.99（420）交付

共享 Linux 将磁盘、网络、内存和工作区驱动直接编入内核。内存可以在启动脚本执行前开始扩充。安装 App 后沿用现有镜像和工作区。如果新内核无法启动，Floe 会在确认虚拟机已停止后使用原版启动文件重试。 [发布说明](../notes/RELEASE_NOTES_1.8.99_BUILD_420.md)

## 构建与交付

- 源码固定于 `6cffd179ae1309837744f06b94852c3eac96e851`／`v1.8.99`，标签对象为 `719b042f061b6a337b662932047acf846d14abea`。使用 Xcode 27.2（27B52）和 iPhoneOS 27.2 编译、签名及上传。已核对原始设备构建、签名 IPA、四个扩展、18 套符号，以及两个包内的启动文件哈希。 [设备构建](https://github.com/JiangNanGenius/floe-agent/actions/runs/48973449567)
- Apple 确认 420 为 `VALID`、未过期、Floe QA 可安装。420 已加入现有 `publictest1` 并送审，Apple 正在审核。首次独立核验的令牌初始化错误已修正，再次查询后确认同一构建已送审。Apple 状态为 `WAITING_FOR_BETA_REVIEW`。 [Apple 回读](https://github.com/JiangNanGenius/floe-agent/actions/runs/48991737549) · [公开测试](https://testflight.apple.com/join/nz6qeT2J)
- GitHub Latest 和在线 Feather 均已核对到同一份无签名 IPA，包含旧版客户端读取的字段。已完整下载公开安装包，并验证可从该包恢复匹配的 Linux 启动文件。文件大小为 751550043 字节，SHA-256 为 `478f3c6d913240381c9a61f245a556a8562ea5d85d100dc9aa7a0e6476cc6b6d`。 [GitHub Release](https://github.com/JiangNanGenius/floe-agent/releases/tag/v1.8.99) · [Feather](https://raw.githubusercontent.com/JiangNanGenius/floe-agent/refs/heads/main/feather.json) · [发布回读](https://github.com/JiangNanGenius/floe-agent/actions/runs/48991568147)

## Linux 宿主机对照

相同的 ARM64 引擎、资源设置和公开原版镜像磁盘副本，分别使用 419 与 420 的启动文件，每种配置交替跑五组。计时从创建虚拟机开始，单位为秒。混合任务覆盖校验、磁盘同步写入和 Python 计算。另在同一合成磁盘上从 419 升级到 420，核对了原项目持久文件的内容。 [内核产物](https://github.com/JiangNanGenius/floe-agent/actions/runs/48971699465)

独立的 GitHub Runner 也完成了五组四核对照，首条命令的中位用时从 250.7 秒降到 242.7 秒（缩短 3.2%）。其两核 419 对照在预热混合任务阶段达到 400 秒试验上限。表中使用同一台本地 Linux 宿主机完成的 20 次冷启动。 [独立 Runner 记录](https://github.com/JiangNanGenius/floe-agent/actions/runs/48973850038)

| 配置 | 协议就绪 | 首条命令 | 达到配置内存 | 首轮混合任务 | 预热后混合任务 |
| --- | --- | --- | --- | --- | --- |
| 4 核 1 GiB | 44.3 → 33.9（-23.5%） | 45.7 → 35.7（-21.9%） | 37.0 → 21.0 | 29.6 → 29.4 | 28.6 → 28.7 |
| 2 核 512 MiB | 50.8 → 34.2（-32.6%） | 52.3 → 36.6（-30.0%） | 38.5 → 19.5 | 30.0 → 31.5 | 28.8 → 28.3 |

Linux 宿主机上的 Clang 反馈编译也进行了独立对照，4 核稳态混合任务 28.6 → 26.9 秒。2 核稳态混合任务 28.2 → 26.1 秒。420 的设备构建使用原有的编译配置。 启动文件与失败回退通过 Swift 6 定向编译验证。iPad 实机上的冷启动时间待测。
