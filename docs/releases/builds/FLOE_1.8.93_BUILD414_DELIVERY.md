# Floe Agent 1.8.93（414）内部交付

本版支持普通聊天调用地图、添加多个途经点、保存和恢复行程，并修复 iPad 横屏时弹出键盘导致的导航布局跳动。 [双语发布说明](../notes/RELEASE_NOTES_1.8.93_BUILD_414.md) · [双语测试说明](../testflight/TESTFLIGHT_1.8_WHATS_NEW_BUILD_414.json)

## 构建与验证

- `v1.8.93` 固定于 `42195210bb5732ed50b55c2a3c0185ebb8ad8557`。标签对象为 `5135e5dfbcb614ab098d2d32a048deb34515638a`，本地发布预检通过。冻结源码仅在已复测的导航源码上更新版本、许可对应标签和发布文案。 [版本可用性](https://github.com/JiangNanGenius/floe-agent/actions/runs/47398599574) · [iPad 键盘复测](https://github.com/JiangNanGenius/floe-agent/actions/runs/47338346828)
- 云端 Xcode 27.2（27B52）完成 iPhoneOS arm64 Release 编译、签名、Apple 校验与上传。定向测试通过，App 和四个扩展均核对为 1.8.93（414），设备恢复包、签名 IPA 和 18 套调试符号已加密留存。 [构建和上传](https://github.com/JiangNanGenius/floe-agent/actions/runs/47399261524)

## 内部 TestFlight

2026-12-04 22:15 UTC 独立读回 App Store Connect，构建为 `VALID`、未过期，唯一关联组为私有内部 Floe QA，内部状态为 `IN_BETA_TESTING`。中英文测试说明已经从 Apple 读回核对。 [独立 Apple 核验](https://github.com/JiangNanGenius/floe-agent/actions/runs/47436320941)

交付范围为 Floe QA 内部 TestFlight。实地导航、锁屏轨迹和实体设备间同步待真机验收。
