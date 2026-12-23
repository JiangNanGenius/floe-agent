# Windows 本机 WebUI 与设置验收

2026-12-23，从本地 Windows 工作台 `6e2d21eef` 继续开发。此功能未进入现有 Preview 1 安装包。本轮不改发行版本、签名、更新源或发布权限。

## 入口和隔离

- 以 iPad 441 的 `FloeWorkbenchSidebarFooter` 为参照。Windows 侧栏底部只有 44 × 44 的齿轮，悬停及无障碍名称为“设置”或“Settings”。通用默认打开，WebUI 位于常规偏好与更新之间。开启即显示“打开网页”或“Open in Browser”。原有设备页移到设置分类内，沿用已有配对、项目与文件授权、连接、主备及角色控制。
- 每次启动默认关闭。只绑定 IPv4 本机随机端口，开启不修改其他网络设置。一次性配对票据有效两分钟，网页凭据有效 30 分钟，重新配对替换旧会话。关闭时立即撤销并停止监听，保留桌面任务。网页刷新需从桌面重新打开。配对票据只放在打开链接的片段中，不写入配置、回执或验收记录。
- Windows 本次只提供“独立对话”。本次开启时生成范围标识，网页看不到旧对话、本地文件夹或其他设备授权的项目。执行沿用本机模型及任务存储，仅可通过已有提问工具请求桌面答复，不开放文件、命令、网页工具、扩展或远程审批。沿用模型配置意味着消息会交给用户选定的模型。网页断开后任务继续，原机接手新轮次后旧网页失去该会话权限。
- 开启期间最多 100 项。请求体上限 32 KiB，任务输入上限 16 KiB，长回答只向网页返回前 65536 个 UTF-16 单元以内的完整字符并提示在桌面查看。创建与操作编号同一事务入库。相同操作重试返回已创建任务的当前状态，换内容或跨开启周期复用旧操作均拒绝。停止也先写防重记录。网页没有自动重发写入或审批的入口。

## 复验

WebUI 四个文件来自 [共享静态目录](../../FloeWebUI/public/)，经 [App 工程](../App/FloeAgent.csproj) 直接嵌入。Windows 工作流加入对应触发路径、稀疏检出及空文件检查。SHA-256 清单与日志保存在本机 `Local/Artifacts/floewin/webui-host/`。从仓库根目录对指向隔离构建的环境变量执行以下命令。App 旁须包含同平台的 Core 子进程和依赖。

```sh
python3 FloeWindows/Qualification/web_ui.py "$APP" "$EVIDENCE/ui"
python3 FloeWindows/Packaging/verify_app.py "$APP" "$EVIDENCE/ui-task" --task-console
python3 FloeWindows/Qualification/device_tasks.py "$DEVICE_TESTS"
```

- macOS arm64、.NET SDK 10.0.405、已有 Swift 核心、回环模型。实际 Avalonia 应用的隔离测试通过 38 项检查，见 `web-smoke.log`。覆盖中英文、浅深色、最小尺寸、侧栏收放、齿轮焦点与 Enter 路由、通用及设备配对入口、无模型、非法来源含 null、异常 JSON、长度、静态路径、一次性配对、防重、待答、拒绝远端代答、桌面答题、结果、停止、本机接手、关停后任务继续和重开失效。模拟模型共收到 5 次请求。桌面控件由程序触发路由事件，未注入实际 Windows 按键。
- `browser.log` 记录隔离 Edge 159 通过 Windows 宿主业务代码运行真实网页。匿名管道提供一次性入口，浏览器配对后立即无片段，实查单个回环监听和关闭后的零监听。五个静态路由响应与四个源文件逐字节一致。网页打开单齿轮设置后发起一项任务，宿主夹具提交合成答复，Swift 核心两次调用回环模型，网页取回结果。断开后页面清空。未在系统浏览器地址栏或屏幕中展示凭据。
- `scoped-tasks.log` 和 `ui-task.log` 为同一宿主逻辑的既有项目任务回归，61 项检查及工作台问答、审批、草稿隔离、停止和撤权通过。后续仅更新网页资源、补充来源测试并复验。设备截图未启用实际连接，未用真实配对信息。旧图、首次编译错误、超长请求后的连接复用问题及焦点回归记录均单独保留。
- 本轮没有使用用户的 Windows 电脑或在线模型，未在原生 Windows 验证 Shell 打开默认浏览器、系统托盘、DPAPI、实际配对、安装或升级，未运行远程工作流。

## 构建与内容核对

静态资源来自 `c42cb7bcd`。CSS、JS、PNG、HTML 的 SHA-256 前缀依次为 `7b8246e2c3db`、`e24e7a53cb8e`、`e490ab13f0ee`、`7580a74b4493`。清单见 `assets.sha256`。首版网页及带文字按钮的截图另存，当前对照见 `compare.html`。此前的超长请求失败通过在 413 后关闭该连接修复。网页来源测试包含正确票据加 null 来源被拒、同一票据以同源请求正常配对、重复使用被拒。

在独立副本用离线依赖运行 `dotnet publish FloeWindows/App/FloeAgent.csproj -c Release --self-contained true -r win-x64 -p:RestoreLockedMode=true -p:EnableWindowsTargeting=true -p:DebugType=None -p:DebugSymbols=false -m:2`。锁文件未变，导出目录为 `win-x64-managed/`。主程序、运行时、SQLite、libsodium 均为 PE32+ x86-64。两份 FloeAgent.dll 都已逐字节查验四个嵌入资源，Windows Release 程序集 SHA-256 为 `aa566390f0bc073501859618641ffd16a6ba50c211eeef0a25cad14924a98fe3`。该目录尚未装配 Windows 版 Swift 核心和 Iroh DLL，不能作为完整安装包交付。
