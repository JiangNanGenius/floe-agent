# Windows 远程任务工作台与中断恢复验收

2026-12-23，本轮从 `d062f2f34` 开始。归档前 `main` 为 `81b0631fc`，两者之间没有 Windows 文件变更。仅验证本地开发版本，没有更改 Preview 1 发行版本号、更新源或公共协议。此前跨设备与回环测试见 [设备网络记录](DEVICE_NETWORK_V2.zh-CN.md)。

## 操作与边界

- 工作台侧栏可筛选远程任务，Windows 托盘菜单可直接进入。列表和会话展示来源、项目和当前状态。优先使用配对名称或匹配公钥的成员名称，缺失时显示短标识。名称不参与鉴权。撤权删除对端可访问的归属与回执，本机历史只保留用于辨认来源的短标识和轮次，删除会话时一并删除。
- 在 A 编辑时，B 需要操作只提示查看任务。进入 B 后，提问独占输入区并聚焦，审批显示文件动作、路径、内容或补丁，技术详情保留原文。草稿按会话隔离，回答仅在同一问题仍有效时保留。停止、答题和审批都要匹配当前视图和轮次。完成提示带任务名，新的状态替换旧提示。
- 创建请求先占用操作编号。会话、首条消息、归属、运行边界及已受理回执在同一事务提交后才启动模型。已受理表示存在这轮任务，完成状态以进度为准。重启将遗留运行标为中断。控制操作结果不明时保持待核对，只查回执，不自动执行写入、继续任务或沿用审批。旧记录缺少目标时只显示来源和项目。核对会话和项目文件后，用户可以手动确认在本机接手。
- 切换会话或远端离线不取消主机任务。撤权和停止仍使用现有授权与取消路径。工作台展示的项目来源不能授予本机权限，也不能使原项目授权看到本机接手后的新轮次。

## 复验

macOS arm64，.NET SDK 10.0.405，独立源码副本、离线依赖和两个编译作业。兼容宿主在 App 和测试程序的输出目录分别放置已验证的同平台 `Core/FloeCoreHost` 及依赖库。设置 `FLOE_OTA_ARCHIVE` 指向已归档的原签名 Preview 1 ZIP。开发构建在独立副本执行，Win-x64 使用带原始锁文件的另一副本。

```sh
dotnet build FloeWindows/Qualification/DeviceTasks -m:2 -p:UseSharedCompilation=false
python3 FloeWindows/Qualification/device_tasks.py "$TEST_DLL"
python3 FloeWindows/Packaging/verify_app.py "$APP" "$EVIDENCE/ui" --task-console
dotnet publish FloeWindows/App/FloeAgent.csproj -c Release -r win-x64 --self-contained true \
  -p:RestoreLockedMode=true -p:EnableWindowsTargeting=true -p:UseSharedCompilation=false \
  -p:DebugType=None -p:DebugSymbols=false -m:2 -o "$OUTPUT"
```

本地还传入 `-p:RestoreSources="$NUGET_PACKAGES" -p:NuGetAudit=false`。本轮记录保存在 `Local/Artifacts/floewin/task-console/`。

1. `scoped-tasks-export.log` 共 51 项通过。用 Preview 1 表结构合成含设置、完成历史、图片引用、运行中会话和旧操作编号的数据库，打开后逐项核对。另起 .NET 子进程，真实创建请求入库后在首次运行通知处直接退出，未正常释放连接。重开后按原编号查询、重送创建、取回中断进度均指向同一轮。模拟未完成审批和旧版不完整、损坏的回执，核对重复请求保持待定、改参冲突、项目无新增文件、撤权清除内容并保留防重。另覆盖真实 Swift 子进程、合成模型、项目与文件授权、接手隔离、签名 ZIP 和模拟换源。
2. `ui-smoke.log` 与 `ui/` 来自实际 Avalonia App 的隔离窗口、路由按钮事件、焦点断言和渲染结果。先保持 A 草稿，让 B 提问，切换 A/B 和语言，尝试旧按钮，回答 Report、拒绝创建 review.txt，核对文件不存在及最终答复。再停另一任务，检查中断提示和撤权。初次测试暴露控件重复挂载，已修复并保留失败记录。旧完成浮层遮挡和答题焦点问题保留初版截图供对照。未连接真实手机，设备身份为合成输入，本次没有重跑 Iroh 或真实断网。
3. `win-build.log`、`win-pe.txt`、`binaries.sha256` 留存交叉编译及校验结果。Win-x64 主程序和运行库为 PE32+ x86-64，锁文件一致。主程序集 FloeAgent.dll SHA-256 为 `25a50103dda06226862dac6a207fdee630a5edaf5c7651b2b1230b2ba838a773`。输出仅含本次 .NET 发布部分。

## 尚未验证

当前无可用隔离 Windows 运行环境。Windows 桌面真实键鼠及托盘、DPAPI、Windows 版 Swift 与 Iroh 联合运行、安装包、旧版就地升级、断电和 OTA 安装回滚仍需原生验收。合成旧库不代表真实用户数据迁移。此次没有使用用户电脑、推送或发布。
