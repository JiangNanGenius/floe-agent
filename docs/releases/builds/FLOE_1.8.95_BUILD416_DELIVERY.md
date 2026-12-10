# Floe Agent 1.8.95（416）TestFlight 交付

本版补充 Linux 客机启动诊断，允许在符合条件的控制台中断后复用原磁盘重试，并统一 SSH 主机验证、命令和交互终端的连接时限及认证前重试。交付范围为内部与公开 TestFlight。 [双语发布说明](../notes/RELEASE_NOTES_1.8.95_BUILD_416.md) · [双语测试说明](../testflight/TESTFLIGHT_1.8_WHATS_NEW_BUILD_416.json)

## 构建与验证

- `v1.8.95` 固定于 `e771fa81274b80bc35a05cde45a87f4300965963`，标签对象为 `ee46992a74bd831f67c44ebb162a1e14108663cd`。Apple 版本可用性检查、XcodeGen 再生成、依赖固定检查和 `release_preflight.sh v1.8.95` 均通过。 [版本可用性核验](https://github.com/JiangNanGenius/floe-agent/actions/runs/48449942488)
- 云端 Xcode 27.2（27B52）通过定向测试、iPhoneOS arm64 Release 编译、签名及 Apple 校验。Apple 于 2026-12-10 04:39 UTC 接收上传。复核了签名包中主应用及四个扩展的版本号和 18 套调试符号，保留了与冻结源码对应的加密设备包、签名包和符号。 [构建和上传](https://github.com/JiangNanGenius/floe-agent/actions/runs/48450759878)
- Linux 启动和 SSH 恢复逻辑已通过 31 个 Linux 定向测试和 16 个 SSH 定向测试，包含模拟高延迟连接。用户的 iPad、已安装客机和实际 VPN 路径需用 416 复测。

## 内部 TestFlight

2026-12-10 04:51 UTC，Apple 读回确认 416 为 `VALID`、未过期，现有 Floe QA 组为 `IN_BETA_TESTING`，中英文测试说明与冻结资料一致。 [内部可用性回执](https://github.com/JiangNanGenius/floe-agent/actions/runs/48450759878)

## 公开 TestFlight

2026-12-10 04:56 UTC，Apple 独立读回确认 416 已关联现有 `publictest1`，有一条 Beta 审核提交，状态为 `WAITING_FOR_BETA_REVIEW`。中英文测试说明和审核备注已核对，审核通过后的自动通知已启用。 [送审](https://github.com/JiangNanGenius/floe-agent/actions/runs/48475585418) · [独立读回](https://github.com/JiangNanGenius/floe-agent/actions/runs/48475719697) · [自动通知核验](https://github.com/JiangNanGenius/floe-agent/actions/runs/48475468689) · [公开测试入口](https://testflight.apple.com/join/nz6qeT2J)
