# Floe Agent 1.8.102（423）交付

[本版更新](../notes/RELEASE_NOTES_1.8.102_BUILD_423.md)涵盖专业工作台、作品助手、多盘切片、局域网打印服务与 CAM 复核。

## 构建与渠道

- 标签 [v1.8.102](https://github.com/JiangNanGenius/floe-agent/tree/v1.8.102) 固定于 `1def88e9f73eaf21e05acdb748d08a25935fd671`，标签对象 `ede02a695c90cc7e7b1560420d00e122cf33338c`。
- 使用 Xcode 27.2（27B52）、iPhoneOS 27.2 和 XcodeGen 2.45.3。执行工程生成检查、原生依赖校验、`stage_resident_fast_boot.py` 和 `bash FloeAgent/scripts/release_preflight.sh v1.8.102`，在独立检出目录用 `xcodebuild -scheme FloeAgent -configuration Release -sdk iphoneos -destination 'generic/platform=iOS' -jobs 6 build` 编译。CAD 文件读写仍有 Swift 6 主线程隔离兼容警告。
- [分发签名与上传](https://github.com/JiangNanGenius/floe-agent/actions/runs/49235985739)完成 Apple 校验和上传，最后的状态轮询超时。Apple 在 2026-12-14 07:46 UTC 接收本次唯一上传，08:09 UTC 独立回读已为 `VALID`、未过期、`IN_BETA_TESTING`，Floe QA 可安装。
- [GitHub Release](https://github.com/JiangNanGenius/floe-agent/releases/tag/v1.8.102) 和 [Feather](https://raw.githubusercontent.com/JiangNanGenius/floe-agent/refs/heads/main/feather.json) 的[发布任务](https://github.com/JiangNanGenius/floe-agent/actions/runs/49238212701)成功。已下载公开 IPA，核对主程序、四个扩展、Linux 启动文件和加速工具。文件 752314245 字节，SHA-256 为 `60b1722b252ae44881f802ce706f38bdc2238931a8a3029d80c57d8edad50f6a`，与线上记录一致。Feather 更新提交为 `86514579442ca56d302768e50110f97ed25a67c7`。
- 签名产物已通过本地验签，主程序、四个扩展、UUID、49 个符号文件及包内启动资源核对通过。
- [外测提交](https://github.com/JiangNanGenius/floe-agent/actions/runs/49245261257)成功。2026-12-14 08:35 UTC 回读确认已关联 `publictest1`，状态为 `WAITING_FOR_BETA_REVIEW`，尚未确认公开可安装。本轮未变更正式 App Store 提交。

## 本地验收

本轮以真实编辑器、测试工程及注册工具验证保存和回读。助手用例直接调用应用的工具或服务，未用外部模型逐项对话。界面检查使用同一台固定 iPad 模拟器。未在用户真机或真实生产设备上执行。

| 范围 | 主要检查 |
| --- | --- |
| 二维与三维 CAD、建筑 | 二维约束与撤销、分页读取、保留原图的三维副本、壳体开口、装配和物料清单、墙体饰面与重开 |
| 3D 打印 | 从「空间」新建、添加立方体、切片、查看当前盘和局域网入口、打开助手。实测网格修复与撤销、分盘结果、过期设置拦截、助手修改和重开、FDM 与树脂切片文件 |
| 打印服务 | Mac 和 iPad 模拟器分别对接隔离的 Moonraker、OctoPrint 服务，覆盖鉴权、拒绝重定向、文件上传、重复发送、回执丢失和任务匹配。未连接打印机或发送开打指令 |
| CAM 与工程计算 | 从 CAD 打开加工、保存和恢复工序、复核刀路与导出、检查原件变化。制造单元和工程计算验证助手调用、计算结果和重开。未控制机床 |
| 电子、地图、化学与生物工程 | 原理图与 PCB 同步、检查和物料导出；地图标注、图层和外部修改保护；教学资料保存、查找、定位与文件导出 |
| 文档与协作 | Word、Excel、PowerPoint 助手写回，Office 连续保存，LaTeX 工程及 PDF，手记笔迹和 PDF 修改，画布关联与撤销，会议音频、纪要、Word 导出及重开 |
| 图片、绘画、矢量、图示与字体 | 图片选区和历史、像素回读、连续笔迹、透视草稿保护、矢量文字轮廓、流程图锁定范围和 PDF、字形导出再导入 |
| 音视频与乐谱 | 音频波形与配乐衰减、复合片段内编辑、重新打开及 MP4 轨道回读，音乐合成、外部编辑刷新、乐谱中断恢复与回放事件 |
| 代码与游戏 | 原生编辑器保存与重开、高亮后撤销和重做、助手更新与草稿冲突，游戏助手读取工作区修改、编辑、回退和构建源码包 |

执行 `xcodebuild build-for-testing` 和 `xcodebuild test-without-building`，分别使用 FloeAgent 与 FloeIntegrationAcceptance 对应的测试包。共 250 个不同用例，18 个曾失败，修复实现或测试数据后按受影响范围复测，最终逐项通过，无跳过。未运行全量测试。模拟器已关闭。打印另执行 `python3 -B FloeAgent/Qualification/Printing/Validation/print_service_checks.py` 并在模拟器运行同一客户端。实际收件、设备端开打和物理效果由用户验收。
