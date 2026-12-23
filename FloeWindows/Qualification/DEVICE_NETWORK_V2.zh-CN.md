# Windows 设备网络 v2 验收记录

2026-12-23 · 本地开发版，基线 `bb772556a`。已发布的 Preview 1 仍使用旧协议。工作流仅新增共享向量的检出目录和触发路径。未触发远端构建。

## 代码审核入口

- [公共约定](../../docs/FLOE_DEVICE_NETWORK_V2.zh-CN.md)与 [12 个任务样本、6 个网络样本](../../docs/vectors/device-network-v2/)由各端共用。v1 全局远控和 v2 项目授权分开检查。
- [设备设置](../App/DevicesDialog.cs)分别控制三个角色、跨网中继、主备中心、配对、项目和文件授权。[网络引擎](../Link/src/Floe.Windows.Link/Internal/NetworkEngine.cs)维持主备连接。[目录](../Link/src/Floe.Windows.Link/DeviceNetwork.cs)只保留短期租约和密文队列。
- [任务宿主](../App/DeviceTasks.cs)调用[桌面执行入口](../App/Runtime.cs)。[回执和归属](../App/DeviceStore.cs)绑定对端、授权和运行轮次。变更先持久化 pending，未知结果由客户端先查回执。撤权清理回执及访问关系，保留防重记录和本机任务。离线不取消本机执行。
- 项目任务可使用提问、清单、公开网页和获准的项目文件工具。每次写入独立审批。项目远控不开放本机 shell、后台作业或扩展。用户在原会话另开本地轮次后，原项目权限不能读取或控制该轮次。
- [更新下载](../Updates/src/UpdateDownloader.cs)在指定网络故障时切换 GitHub 下载路径。仍需通过独立签名、版本、制品身份、长度、SHA-256 和落盘复验。

## 本轮实测

macOS arm64，.NET 10.0.405，Rust 1.98.1，Iroh 1.2.0。使用隔离目录、合成项目、回环模型和原有 Swift 执行核心。原始日志与截图保存在本地证据目录 `floewin/network-v2`。

| 证据 | 结果 |
|---|---|
| `linkv2.log` | 托管测试 65/65，包含两组公共向量、未授权转发、发送者伪造、租约、队列、拒绝后不换源 |
| `scoped-tasks.log` | 42 项通过。涵盖实际进程调用、重启后回执、参数冲突、防重、游标、分片校验、撤权、换根、同会话本地接手、答题、审批、追加和停止 |
| `interop-2.log` | 复用 `ac165960e` 的 Swift 客户端。丢弃创建回复、断开重连、查询回执和重发原请求只执行一次。三轮模型请求，答题和拒绝写入均生效。20 字节结果验真，保留配对时撤项目权限后回执和结果均被拒绝 |
| `routes-3.log` | 四个真实本机 Iroh 端点，内层认证和密文 exchange 成功。20 轮强制关闭主中心连接后验证备中心、原连接与备用连接，最长 3058 ms，恢复主中心最长 3736 ms。主中心撤权时备中心仍在线，未绕行。未测物理换网或跨网任务在途切换 |
| `ui-smoke.log`、`ui/` | macOS 上打开实际工作台和设备面板，SQLite、旧协议动作和 Swift 流式回复通过 |
| `ota-rehearsal.log`、`scoped-tasks.log` | 隔离测试密钥和本地服务验证错误签名、错误通道、版本和篡改拒绝。模拟 GitHub 故障后通过备用接口读取真实签名清单并校验留存的 117797208 字节 Preview 1 ZIP。未访问线上渠道 |
| `win-x64.log`、`win-x64.sha256` | 锁定依赖交叉编译 win-x64，检查 EXE、CoreCLR、SQLite、libsodium 的 x86-64 PE 类型。此次交叉编译不含 Windows Swift 和 Rust 产物 |

## 复验

在仓库根目录运行。Mac 验证时使用独立源码副本和已缓存依赖，避免覆盖 Windows 锁文件。将构建好的同平台 FloeCoreHost 及依赖置于测试宿主旁的 Core 目录，原生 Iroh 库放在测试宿主旁。Windows 目标框架为 net10.0-windows。可设 `FLOE_OTA_ARCHIVE` 指向留存的 Preview 1 ZIP。

```sh
dotnet test FloeWindows/Link/tests/Floe.Windows.Link.Tests
dotnet build FloeWindows/Qualification/DeviceTasks
python3 FloeWindows/Qualification/device_tasks.py "$TEST_APP" --routes
python3 FloeWindows/Qualification/ota.py
python3 FloeWindows/Packaging/verify_app.py "$APP" "$EVIDENCE/ui"
python3 FloeWindows/Qualification/interop.py --app "$TEST_APP" --swift-cache "$SWIFT_CACHE" --scratch "$SCRATCH"
dotnet publish FloeWindows/App -c Release --self-contained true -r win-x64 -p:RestoreLockedMode=true -p:EnableWindowsTargeting=true -o "$SCRATCH/win-x64"
```

`TEST_APP` 为 Floe.Windows.DeviceTests.dll 的绝对路径，`APP` 为同平台应用程序。互通脚本仅用于 Mac，独占现有 SwiftPM 测试缓存并使用 `--skip-build`。仅在隔离的本机目录使用，配对信息通过匿名进程管道及受限 FIFO 传送。

共享库使用 `cargo build --offline --locked -j 6` 构建。归档包含 Cargo.toml、Cargo.lock、四个 Rust 源文件和 C 头文件。七项与当前源码逐字节相同。ABI 1，21 个导出符号。Mac 动态库 SHA-256 为 `d51591845320d957327c15a893ed1fe6c877774d40da4aadf54490e787e9aa4b`。将 `EVIDENCE` 设为上述本地证据目录的绝对路径即可复核。

```sh
(cd FloeWindows/Link/native/floe-link-native && shasum -a 256 -c "$EVIDENCE/native/source.sha256")
(cd "$EVIDENCE/native" && shasum -a 256 -c library.sha256)
```

## 待原生验证

需在隔离 Windows 11 x64 环境编译当前 Rust DLL 和 Swift 子进程，验证 DPAPI、NTFS 硬链接与重解析点、托盘退出与恢复、开机启动、NSIS 安装卸载、版本切换、启动失败回滚及保留数据。另需真实跨网中继、网卡切换和移动端任务在途恢复验收。本轮未使用用户设备、发布安装包或改动线上更新源。

## 追加验收 · 显式回环绑定

早期库用于本机互通时，票据只列出 IPv4 回环地址，但进程仍有额外 IPv6 通配监听。先前互通结果只能证明本机通信成功，不能证明监听范围。Iroh 1.2.0 的单次 `bind_addr` 只替换对应地址族的默认绑定。首次只清除默认传输后，进程启动时仍观察到短暂的额外 UDP 套接字。

[修复](../Link/native/floe-link-native/src/endpoint.rs)仅对显式回环地址清除两个默认 IP 传输并禁用网关端口映射探测，随后只绑定请求地址。无指定地址及普通网络地址的双栈配置保持原样。端口查询仍优先 IPv4，单 IPv6 回环时返回对应端口。中继选择独立保留，隔离测试须关闭中继。

- 在原生库目录执行 `cargo fmt --all -- --check`、`cargo build --offline --locked -j 2`、`cargo test --lib --offline --locked -j 2 -- --test-threads=1`。两个原生回归均通过。IPv6 测试需要系统支持 IPv6 回环，本次 Mac 已实际运行。
- 未启用进程级隔离时，通过 C ABI 分别创建 `127.0.0.1:0` 和 `[::1]:0` 端点。每个端点创建后用 `lsof -nP -a -p "$PID" -iUDP` 连续采样 20 次，均只有指定地址和 ABI 返回的端口。保留 ABI 1、21 个导出符号和原 Cargo.lock。常规公网及自选中继未联网测试。
- 修复版 Mac arm64 库单独保存在证据子目录 `native-loopback`。SHA-256 为 `58e097d98426cf4424719508a1a48e021f1c46a9088ce1bd17bda18c99c79516`。上文复核命令中的 `native/` 改为 `native-loopback/` 即可检查新版本。旧库仅作历史对照。

## 追加验收 · Android API 33 到 Windows 任务服务

2026-12-23，Android 线在 API 33 模拟器运行已签名 b05。执行端是 macOS 上的 Windows 任务服务、Swift 子进程、隔离 SQLite 和回环模型。沿用 `c20f3b733` 的托管产物，仅在独立副本替换为 `a48454a9a` 对应的修复版动态库。旧库首轮发现额外 IPv6 监听后停止，任务和回执均为零。

- 第二轮使用一次性身份、受限 FIFO 和单个预授权合成项目。禁用中继，进程级限制和系统采样共同核对回环监听。模拟器通过 `10.0.2.2` 访问 Mac 回环地址，保留端口和真实 Iroh 身份。未更改用户设备。
- 宿主只运行一个任务，三次模型请求。答题和拒绝写入均生效。创建、答题和审批对应三个不同操作 ID、同一轮次。项目目录为空，未生成 `review.txt`。Android 线确认取回的 20 字节结果与宿主一致，SHA-256 为 `43cb81ca77fd3634ce62968dd5d753722bc47bb4bbe8492eb448da06aeb57bcb`。
- 保留配对并撤销项目后，Android 线确认项目和操作消失。宿主仍保留一个已完成任务及三条防重记录，授权、回执和远程归属记录均为零。宿主正常退出后，外层脚本最后一次只读复查报 SQLite OperationalError。确认无写入进程、WAL 和共享内存文件后，以只读不可变快照复验，完整性、外键、计数及结果摘要均通过。
- 新库另在无进程隔离的四节点回环下通过 20 轮断连。切换最长 2511 ms，恢复最长 3023 ms，62 次进程采样均只见回环地址。该组测试与 Android 单任务验收分开进行。
- 已清除两轮临时配置、配对管道、信号文件和合成项目。保留脱敏计数、原始错误、复验记录、库与源码摘要。此次未运行 Windows 原生桌面、真实跨网中继或安装升级。
