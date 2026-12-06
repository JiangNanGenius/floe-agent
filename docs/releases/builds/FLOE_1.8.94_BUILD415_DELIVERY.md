# Floe Agent 1.8.94（415）TestFlight 交付

「设置 → 联网搜索」新增 Google Vertex AI Search 和 Jina Search。Vertex AI Search 查询用户在 Google Cloud 搜索应用中配置的公开网站，已保存的 Google 可编程搜索账户仍以旧版配置提供。 [双语发布说明](../notes/RELEASE_NOTES_1.8.94_BUILD_415.md) · [双语测试说明](../testflight/TESTFLIGHT_1.8_WHATS_NEW_BUILD_415.json) · [Issue #27 回复](https://github.com/JiangNanGenius/floe-agent/issues/27#issuecomment-7450495887)

## 构建与验证

- `v1.8.94` 固定于 `f6428093241f60cbbc22736eb0ada604f52dac73`，标签对象为 `5f7af0ea79bd70bdfc1dfb3b0eeb831094c40bed`。Apple 确认可用版本号，XcodeGen 再生成和 `release_preflight.sh v1.8.94` 通过。 [版本可用性核验](https://github.com/JiangNanGenius/floe-agent/actions/runs/47601011130)
- 云端 Xcode 27.2（27B52）完成 iPhoneOS arm64 Release 定向测试、编译、签名、Apple 校验及上传。核对了签名包、主应用和四个扩展的版本号，以及 18 套调试符号。 [构建和上传](https://github.com/JiangNanGenius/floe-agent/actions/runs/47601879266)
- Android 搜索组件编译通过。经本地模拟服务验证普通聊天搜索工具的 Vertex 请求、返回结果及旧配置隔离。真实 Google Cloud 账户和 iOS 真机搜索待实际使用验证。

## 内部 TestFlight

Apple 于 2026-12-06 05:58 UTC 确认构建为 `VALID`、未过期，Floe QA 为 `IN_BETA_TESTING`，并核对了中英文测试说明。 [Apple 内部可用性核验](https://github.com/JiangNanGenius/floe-agent/actions/runs/47601879266)

## 公开 TestFlight

2026-12-06 06:05 UTC 独立读回，415 已关联公开测试组 `publictest1`，存在一条审核提交，状态为 `WAITING_FOR_BETA_REVIEW`。中英文测试说明和审核备注与冻结资料一致。Apple 确认自动通知已启用，通过后由 TestFlight 开放该构建。 [送审](https://github.com/JiangNanGenius/floe-agent/actions/runs/47616021758) · [独立回读](https://github.com/JiangNanGenius/floe-agent/actions/runs/47616093400) · [自动通知核验](https://github.com/JiangNanGenius/floe-agent/actions/runs/47615955610) · [公开测试入口](https://testflight.apple.com/join/nz6qeT2J)

首次调度在读取 GitHub CLI 日志时停止，发生在送审前。修正日志读取后，后续调度完成一次正式提交。 [首次调度记录](https://github.com/JiangNanGenius/floe-agent/actions/runs/47615814187)
