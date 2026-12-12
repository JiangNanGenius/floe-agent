# Floe Agent 1.8.98（419）交付

首次调用 Linux 或手动启动时，会在聊天或执行环境中显示实际阶段和用时。执行环境设置可查看最近一次启动日志，并可打开默认关闭的「打开 Floe 时预启动 Linux」。远程 SSH 任务轮询超时会保留任务状态，后续由同一主机、同一任务的最终回执结算。 [发布说明](../notes/RELEASE_NOTES_1.8.98_BUILD_419.md)

## 构建与交付

- `v1.8.98` 固定于 `df6d84e720447bb913b05d21ef401566df9e7d2b`，标签对象为 `9da5ef0b5bb664fade5625025fca38c4cae78912`。 冻结标签预检、定向测试和 Xcode 27.2（27B52）iPhoneOS 27.2 arm64 Release 编译均通过。已核对原始设备构建、签名 IPA、四个扩展与 18 套调试符号。 [构建和上传](https://github.com/JiangNanGenius/floe-agent/actions/runs/48895268151)
- Apple 确认 419 为 `VALID`、未过期，现有 Floe QA 可安装，双语测试说明已读回。现有 `publictest1` 已加入 419 并提交 Beta 审核，复查状态为 `WAITING_FOR_BETA_REVIEW`。 [Apple 回读](https://github.com/JiangNanGenius/floe-agent/actions/runs/48921386465) · [公开测试](https://testflight.apple.com/join/nz6qeT2J)
- GitHub Latest 和在线 Feather 均已读回 419，当前与旧版客户端字段指向同一无签名 IPA。文件大小为 736841301 字节，SHA-256 为 `b5e4e712a45ae5c18127881a443b0ecc5107c49e92fa016c27a0a08c307482aa`。 [GitHub Release](https://github.com/JiangNanGenius/floe-agent/releases/tag/v1.8.98) · [Feather](https://raw.githubusercontent.com/JiangNanGenius/floe-agent/refs/heads/main/feather.json) · [发布回读](https://github.com/JiangNanGenius/floe-agent/actions/runs/48921674221)

## Linux 宿主机对照

在同一 Linux 宿主机复用固定 ARM64 镜像、内核、原磁盘的副本及相同资源设置。冷启动计至 supervisor 握手成功。启动后执行工作区打开、校验、磁盘写读与 Python 计算，核对输出及退出状态。时间单位为秒。

| 配置 | 冷启动 | 启动后混合任务 |
| --- | --- | --- |
| 4 核 1 GB，第 1 组 | 60.582 → 48.652 | 22.121 → 17.451 |
| 4 核 1 GB，第 2 组 | 60.498 → 57.352 | 31.163 → 18.171 |
| 4 核 1 GB，第 3 组 | 62.913 → 50.168 | 21.357 → 18.052 |
| 2 核 512 MB | 70.711 → 69.338 | 25.071 → 22.277 |

四核冷启动降幅中位数为 19.7%，混合任务降幅中位数为 21.1%。启动预热与超时处理通过定向 Swift 验证。ARM64 取指缓存通过跨页及自修改代码回归。SSH 模拟回执覆盖超时后取回成功、真实失败、不同主机以及检查点恢复。419 的 iPad 真机启动时间待验证。
