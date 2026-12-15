# Floe Agent 1.8.105（426）交付

[中英文更新说明](../notes/RELEASE_NOTES_1.8.105_BUILD_426.md) · [TestFlight 测试重点](../testflight/TESTFLIGHT_1.8_WHATS_NEW_BUILD_426.json) · [查询方式与实现范围](../../FLOE_IOS_UPDATE_PLAN_20261216.zh-CN.md)

## TestFlight

2026-12-15 18:24 UTC 回读 App Store Connect。1.8.105（426）有一次上传和一条外测审核记录。

| 渠道 | 结果 |
| --- | --- |
| [签名与上传](https://github.com/JiangNanGenius/floe-agent/actions/runs/49606752853) | Apple 上传状态 `COMPLETE`，构建 `VALID` 且未过期。 |
| 内部 Floe QA | 已核对组关联，状态 `IN_BETA_TESTING`，可安装。 |
| [外部 publictest1](https://testflight.apple.com/join/nz6qeT2J) | [送审任务](https://github.com/JiangNanGenius/floe-agent/actions/runs/49614197002)成功，已关联原组，构建为 `WAITING_FOR_BETA_REVIEW`，审核记录为 `WAITING_FOR_REVIEW`，尚未确认公测可安装。 |

[第一次任务](https://github.com/JiangNanGenius/floe-agent/actions/runs/49613372107)因缺少审核说明在凭据使用前停止。确认 Apple 尚无送审记录后，从提交 `40f64742965d354dfb09e450c2d4e4bb561434ef` 读取[审核说明](../../public-beta/build426/REVIEW_NOTES.txt)并完成送审。构建源码、标签和上传包保持不变。未更改正式 App Store 提交。

## 构建和验证

- [v1.8.105](https://github.com/JiangNanGenius/floe-agent/tree/v1.8.105) 冻结于 `1d22396d044112480f700e1e866db718d6db2ed5`，标签对象 `a7311af550f47955c21346362eae8069724ecc0e`。本地 Xcode 27.2（27B52）、iPhoneOS 27.2、arm64 Release。发布预检通过。签名前后核验主应用、四个扩展、符号、主程序 UUID 和 Linux 启动文件。
- [发布任务](https://github.com/JiangNanGenius/floe-agent/actions/runs/49609718762)使用同一设备构建。[GitHub Release](https://github.com/JiangNanGenius/floe-agent/releases/tag/v1.8.105) 和 [Feather](https://raw.githubusercontent.com/JiangNanGenius/floe-agent/refs/heads/main/feather.json) 已回读。完整下载的无签名 IPA 为 752,787,224 字节，SHA-256 为 `4ac09256a1ff4102a0696ece3c80ec00d7ca83717584396242591a6e98eff19d`。包内版本、扩展和启动文件匹配。
- iPad 模拟器两轮共通过 166 个不同用例，覆盖余额解析和缓存、草稿、会话恢复、文件撤销、执行环境及余额页显示切换。模拟器使用开发工作区，设备构建使用隔离的冻结源码。供应商响应采用本地样例与隔离网络测试，未验证个人账户余额或真机表现。
