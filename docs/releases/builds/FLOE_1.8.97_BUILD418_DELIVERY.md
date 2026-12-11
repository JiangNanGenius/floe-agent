# Floe Agent 1.8.97（418）交付

共享 Linux 在验证启动文件后直接进入 ARM64 内核。设置可显示内核、驱动、磁盘和启动确认进度。检测到 Linux 启动或原磁盘恢复仍有进展时，Floe 会给本次启动一段额外等待时间。 [发布说明](../notes/RELEASE_NOTES_1.8.97_BUILD_418.md) · [测试说明](../testflight/TESTFLIGHT_1.8_WHATS_NEW_BUILD_418.json)

## 构建与验证

- 标签 `v1.8.97` 固定于 `00f3746a852d80ec99b9fa1ed3571d5eb05dd406`，标签对象为 `6eb72ac5c1cdc758ae75af07f9c57acafef1775a`。未用版本检查和冻结标签预检均通过。 [版本核对](https://github.com/JiangNanGenius/floe-agent/actions/runs/48743731223)
- 云端定向测试、Xcode 27.2（27B52）iPhoneOS 27.2 arm64 Release 编译、签名和上传均通过。保留的原始设备构建、签名 IPA、四个扩展和 18 套调试符号已与冻结源码核对。 [构建及上传](https://github.com/JiangNanGenius/floe-agent/actions/runs/48746036486)
- 在 Linux 宿主机用原镜像和实际 ARM64 客机组件验证了直接启动、兼容启动及原工作区重开。四核、1 GB 测试均完成协议握手，兼容启动保留了原虚拟磁盘中的测试文件。此证据覆盖客机组件，iPad 真机启动待验。

## TestFlight

2026-12-11，Apple 确认 418 为 `VALID`、未过期，并且已在现有 Floe QA 组可安装。原上传任务在等待测试组可见性时超时，后续读取确认了同一构建及双语说明。 [Apple 独立回读](https://github.com/JiangNanGenius/floe-agent/actions/runs/48878246690)

同一构建已加入现有 `publictest1`，Apple 状态为 `WAITING_FOR_BETA_REVIEW`，审核通过后自动通知已启用。 [公开测试回读](https://github.com/JiangNanGenius/floe-agent/actions/runs/48878680162) · [公开测试入口](https://testflight.apple.com/join/nz6qeT2J)

## GitHub 与 Feather

GitHub 稳定最新版和在线 Feather 都在 2026-12-11 读回为 1.8.97（418）。无签名 IPA 由原始设备构建打包，大小为 736873586 字节，SHA-256 为 `c95c12651ded5bd82b9602aeb3acf59bb655062e290d2f415930b756cc2756eb`。Feather 的当前和旧版客户端字段都指向同一资产。 [GitHub Release](https://github.com/JiangNanGenius/floe-agent/releases/tag/v1.8.97) · [发布与回读](https://github.com/JiangNanGenius/floe-agent/actions/runs/48880519227)

## 冻结后的启动性能验证

原镜像的驱动加载采样集中在内核的签名验证运算。将文件系统驱动与虚拟设备初始化并行后，四核、1 GB 的同宿主机对照从 67.1 秒降至 62.9 秒，采用 App 代码生成的启动文件复测为 59.6 秒。两核、512 MB 的对照约为 73 秒。以上时间均计至原工作区可访问，并用保留的测试磁盘核对了重启后的文件内容。 [Linux 模块签名](https://docs.kernel.org/admin-guide/module-signing.html)

后续源码在设置中加入了默认关闭的启动预热开关。定向验证覆盖了持久化就绪、缺少镜像和手动启动并发。启动提速及新开关待完成后续 iOS 实包验证。
