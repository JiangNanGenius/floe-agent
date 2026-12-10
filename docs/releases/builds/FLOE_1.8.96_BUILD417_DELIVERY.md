# Floe Agent 1.8.96（417）TestFlight 交付

设置可直接启动设备上的共享 Linux 虚拟机。已有磁盘出现引导进展时，本次启动最多延长 90 秒。加速启动持续无响应且客机确认退出后，Floe 可保留磁盘和 CPU／内存配置，尝试一次兼容启动。恢复任务时沿用已保存的工作区和检查点。 [双语发布说明](../notes/RELEASE_NOTES_1.8.96_BUILD_417.md) · [双语测试说明](../testflight/TESTFLIGHT_1.8_WHATS_NEW_BUILD_417.json)

## 构建与验证

- `v1.8.96` 固定于 `631225acf4e4e175e359288afae3e894402109c3`，标签对象为 `55ec2806777793acb1cd15c71f121e5a3f2952fb`。Apple 未用版本检查和冻结标签的发布预检均通过。 [版本可用性核验](https://github.com/JiangNanGenius/floe-agent/actions/runs/48486468416)
- 云端 Xcode 27.2（27B52）通过定向测试、iPhoneOS 27.2 arm64 Release 编译和签名。校验了主应用、四个扩展、18 套调试符号及对应的加密构建产物。Apple 于 2026-12-10 15:24 UTC 接收上传。 [构建及上传](https://github.com/JiangNanGenius/floe-agent/actions/runs/48543406937)
- 使用模拟客机控制台验证了慢启动延长等待、静默超时和确认退出后重试。真实 SQLite 定向验证连续通过 50 轮，覆盖工作区绑定恢复、并发及事务回滚。
- iPad 模拟器 App 和定向测试包通过编译与签名。执行测试时云端运行器失联。独立探查中的空白 iPad 模拟器也在系统启动阶段超时。实际客机启动及原盘重启待真机复测。 [App 定向测试](https://github.com/JiangNanGenius/floe-agent/actions/runs/48524936576) · [模拟器启动探查](https://github.com/JiangNanGenius/floe-agent/actions/runs/48546415861)

## 内部 TestFlight

2026-12-10 15:37 UTC，Apple 读回确认 417 为 `VALID`、未过期，现有 Floe QA 组为 `IN_BETA_TESTING`，双语测试说明和冻结版本相符。 [内部可用性回执](https://github.com/JiangNanGenius/floe-agent/actions/runs/48543406937)

## 公开 TestFlight

2026-12-10 15:42 UTC，Apple 独立读回确认同一构建已加入现有 `publictest1`，有一条等待中的 Beta 审核提交，状态为 `WAITING_FOR_BETA_REVIEW`。审核备注和双语测试说明已核对，审核通过后的自动通知已启用。 [送审](https://github.com/JiangNanGenius/floe-agent/actions/runs/48583264624) · [Apple 独立读回](https://github.com/JiangNanGenius/floe-agent/actions/runs/48583521177) · [自动通知核验](https://github.com/JiangNanGenius/floe-agent/actions/runs/48582870702) · [公开测试入口](https://testflight.apple.com/join/nz6qeT2J)

## GitHub 与 Feather / GitHub and Feather

2026-12-10（UTC），GitHub 稳定最新版和在线 Feather 源指向同一公开无签名 IPA。发布工作流从封存的原始设备构建打包，回读核对了源码、资产大小和 SHA-256。 / GitHub Latest and the live Feather feed point to the same public unsigned IPA, packaged from the original device build. Source, asset size and SHA-256 were verified after publication. [GitHub Release](https://github.com/JiangNanGenius/floe-agent/releases/tag/v1.8.96) · [发布与回读 / Publication and readback](https://github.com/JiangNanGenius/floe-agent/actions/runs/48651540289)
