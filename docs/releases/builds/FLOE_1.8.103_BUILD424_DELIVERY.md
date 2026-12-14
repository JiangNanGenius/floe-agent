# Floe Agent 1.8.103（424）交付

[本版更新](../notes/RELEASE_NOTES_1.8.103_BUILD_424.md)将打印、切片与加工放入同一 CAD 工程，从三维建模的「工具 → 加工」进入。外部模型可直接准备打印，纯 G-code 与已切片 3MF 可只读预览。

## 构建与渠道

- 冻结标签 [v1.8.103](https://github.com/JiangNanGenius/floe-agent/tree/v1.8.103) 指向 `cace55e33fc0de41ab6ade5c997348b02ce134d6`，标签对象 `d997ebdec02181d829bccbb0bd5299f2b697406b`。
- Xcode 27.2（27B52）、iPhoneOS 27.2、XcodeGen 2.45.3。核对工程生成、原生依赖和 `stage_resident_fast_boot.py` 后，执行 `bash FloeAgent/scripts/release_preflight.sh v1.8.103` 和本机 `xcodebuild -scheme FloeAgent -configuration Release -sdk iphoneos -destination generic/platform=iOS`。主程序和四个扩展版本一致。
- [分发签名与上传](https://github.com/JiangNanGenius/floe-agent/actions/runs/49351272552)通过 Apple 包校验，2026-12-14 17:56 UTC 收到上传回执。工作流最后等待 Apple 处理超时。后续查询沿用同一上传记录。已在本机核验签名、四个扩展、49 个符号文件、UUID 和 Linux 启动资源。
- [发布任务](https://github.com/JiangNanGenius/floe-agent/actions/runs/49354156671)成功。[GitHub Release](https://github.com/JiangNanGenius/floe-agent/releases/tag/v1.8.103) 和 [Feather](https://raw.githubusercontent.com/JiangNanGenius/floe-agent/refs/heads/main/feather.json) 均指向同一无签名 IPA。实下载 752495689 字节，SHA-256 为 `2ae5486d57d697104431fe91c4006033490e69f3896c0156e9ba59439c6088e0`。
- 2026-12-14 19:12 UTC（北京时间 12 月 15 日 03:12）独立确认 Apple 状态为 `VALID`、未过期、`IN_BETA_TESTING`，Floe QA 可安装，英文和简体中文测试说明已回读。
- [外测任务](https://github.com/JiangNanGenius/floe-agent/actions/runs/49369649913)成功。19:24 UTC 独立确认 `publictest1` 已关联，Apple 仅有一条审核记录，状态为 `WAITING_FOR_BETA_REVIEW`。尚未确认可公开安装。

## 本地验收

使用固定 iPad 模拟器串行执行 `xcodebuild build-for-testing` 和 `test-without-building`，覆盖 FloeIntegrationAcceptance 与 FloeAgent 两个方案。按测试标识去重，最终 53 项通过。整合期间组件接口尚未同步导致的首轮编译失败已在模块更新后解决。

- 首轮 40 项通过 39 项。将缺失的 3MF 测试文件和许可加入目标后，3MF 导入、独立复制和修改副本、权限及加工回归共 17 项全部通过。
- 界面与直接导入首轮 5 项中全屏切削入口通过。修复新建工程目录地址与重开不一致、有效切片未恢复预览后，原有 STL、STEP、IGES 断言及打印全流程 4 项复测通过。流程包含添加模型、切片、导出页、打开并取消局域网服务设置、返回建模、再次打开和进入助手。
- 注册助手工具覆盖同一工程读写、切片、过期版本、重放和跨任务拒绝。未以外部模型逐项对话。独立组件测试覆盖打印核心 28 项、加工流程 3 项，以及工作区伴随目录和删除校验 15 项。
- 旧打印工程另存时以当前盘首个对象为建模起点，当前盘为空时选首个可用对象，其余对象留在排版内。旧加工项目保留工序，须确认新工程几何后再计算。旧文件保留。直接复制 CAD 工程不会继承已生成的加工结果或设备回执。
- 本轮未对真实打印设备发件或开打，未控制机床。G-code 预估移动时间不计预热和停顿。未变更正式 App Store 提交。
