# 设备与项目任务 · Devices and project tasks

带设备组件的 Linux 验收构建在原有 CLI 之外提供 `floe-linux device`。三个角色默认关闭，只有 `serve` 监听。设备身份和项目记录由当前系统用户持有。Floe 不提供联网账号、信令、中继或任务存储服务。任务始终在选中的执行机上。普通 `chat` 不调用这些工具。

## 构建

在匹配目标系统 glibc 的 Linux 上使用 Swift 6.2、Rust、Python 3.11+ 和 patchelf。执行机需要共享核心。Shell 还需要可用的 bubblewrap 和用户命名空间。以下路径均使用绝对路径，STAGE 为尚不存在的目录，OUT 为打包输出目录。

```bash
cd FloeLinux
FLOE_BUILD_JOBS=2 bash Scripts/build-device.sh "$STAGE"
FLOE_DEVICE_BIN="$STAGE/bin" FLOE_BUILD_JOBS=2 bash Scripts/package-linux.sh "$OUT"
```

构建脚本按 Windows 共享核心的源码清单校验后，在临时树里应用 Linux 的 App Group、传输及编译适配，使用 Linux 原有的 swift-asn1 固定版本。设备传输复用 FloeWindows/Link/native/floe-link-native 的 Cargo.lock 和 C ABI v1。保留完整目录。省略 FLOE_DEVICE_BIN 时仍生成仅本地 CLI 的包。不同架构或不同 glibc 基线的产物应分目录存放。

## 开启服务

用普通用户将解压目录放在 `~/.local/opt/floe-linux`。设备状态目录与普通命令行任务分开，必须是本人拥有的 0700 真实目录。不要让它包含项目或位于项目内。

```bash
mkdir -p "$HOME/.local/state" "$HOME/.config/systemd/user"
cd "$HOME/.local/opt/floe-linux"
device() { ./floe-linux device --state-root "$HOME/.local/state/floe-linux" "$@"; }
device init
device configure --name "Build PC" --center on --forwarder off --executor off
device diagnose
install -m 644 floe-linux.service "$HOME/.config/systemd/user/"
systemctl --user daemon-reload
systemctl --user enable --now floe-linux.service
device status
```

用 `systemctl --user disable --now floe-linux.service` 关闭。前台可用 `device serve`，指定 `--loopback` 时仅绑定本地回环，必须关闭中继。避免在正在执行任务时更改角色、模型、主备和中继。服务会重新载入，未完成的运行可能中断。

执行角色使用本机选择的模型。基础地址示例需要替换为自身服务，支持 chat、responses、anthropic。使用 HTTPS 或回环 HTTP。默认 systemd 示例适合无需密钥的本机模型。需要密钥时，先停掉用户服务，在前台从本地凭据工具向 `device serve --key-stdin` 管道提供单行密钥，只在该服务进程存活期间使用。不要把密钥写入服务、参数、环境文件或历史。云端协议测试用随机值和回环提供方，每次销毁测试进程和临时目录。真实服务的一次性测试见 README。

```bash
device configure --executor on --provider chat --base-url http://127.0.0.1:8080 --model "$MODEL"
```

## 配对、中心和授权

1. 两端分别执行 `device ticket`，经可信渠道交换配对码，并独立核对 `device status` 所示的完整 64 位小写十六进制公钥。配对码包含地址提示，不要公开。对端票据的一行原文通过标准输入交给 `device pair --peer "$PEER"`。重新配对清除旧授权。用 `device list` 检查权限，`device unpair --peer "$PEER"` 解除配对。
2. 中心开启 `--center on`，为允许登记和发现的设备执行 `device allow --peer "$PEER" --directory on`。成员使用 `device configure --primary "$PRIMARY" --backup "$BACKUP"`，两个 ID 必须已配对且不同。用 `device members` 查看发现结果。20 秒续期，60 秒过期。发现只提供地址，发起任务前仍要核对真实身份。主备可单独指定 off。
3. 跨网必须显式开启。用 `device configure --relay public` 尝试第三方 Iroh 公共中继，用 `--relay "$HTTPS_RELAY"` 指定自有兼容中继，用 `--relay off` 关闭。第三方可能看到地址与连接元数据，有流量限制且不保证可用。优先复用健康连接。中继不可用时仍可使用直连。
4. 使用授权主备转发时，转发节点开启 `--forwarder on`，本机对两个成员分别用 `device allow --peer "$PEER" --forward on`。两端也各自批准所选转发节点和目标对端的 forward。转发只搬运内层 Iroh 数据报，不解密任务。每目标最多 128 报，保留至多 3 秒。它与中心目录、项目控制、文件和旧版远控独立。
5. 在执行机为明确的设备授权一个真实项目。PROJECT 是本机选定的稳定 UUID。省略 `--files` 时只允许项目任务和文本结果，不开放项目文件工具。添加 `--files` 允许模型读取项目及对端读文件，新建和修改都要逐次确认。新建不覆盖已有文件，修改仅限下文所述的文本。另加 `--shell` 才能在逐次确认后在隔离的顶层普通文件副本里执行命令。无外网，修改随副本销毁，不继承主机密钥。若系统禁止创建隔离命名空间，即使已安装 bubblewrap，diagnose 也会显示 shell=false，模型不会获得 Shell 工具。请只授权不含敏感信息的专用项目，文件名过滤无法识别所有秘密。

```bash
device grant --peer "$PEER" --project "$PROJECT" --workspace "$WORKSPACE" --name "Demo" --files
device tasks
device revoke --peer "$PEER" --project "$PROJECT"
```

旧版全局远控开关为 `device allow --peer "$PEER" --remote on`，默认 off。仅投影该对端仍有权访问的任务。它不授予项目创建或文件权限。撤权或变更范围会使旧 grantID 失效，已取回到本机的独立文件由接收方管理。项目任务、审批和回执仅在原机私有 SQLite 中维护。

## 从另一端操作

```bash
device projects --peer "$HOST"
scope=(--peer "$HOST" --project "$PROJECT" --grant "$GRANT")
op=$(cat /proc/sys/kernel/random/uuid)
printf '%s' '阅读项目中的说明并列出待办' | device create "${scope[@]}" --id "$op"
device receipt "${scope[@]}" --id "$op"
device progress "${scope[@]}" --task "$TASK"
device progress "${scope[@]}" --task "$TASK" --after "$CURSOR"
run=("${scope[@]}" --task "$TASK" --run "$RUN")
device result "${run[@]}" --output "$NEW_FILE"
```

从项目列表取得 projectID 和 grantID，从回执取得 conversationID 和 runID。每项变更都需新的操作 UUID。同一操作重试使用原 ID 和原参数。先查回执，pending 不重做，只有 unknown 才允许重发。进度是完整覆盖快照，保存 nextCursor 后按游标续读。终态由 lastTerminal 确认。结果分段读取，每段重验权限，完整摘要匹配才发布到新路径。加 `--path` 取项目内的相对文件。

`approve` / `deny` 加 `--call`，`answer` 加 `--request --question --revision`，`cancel-question` 加 `--request`。这些操作以及 `steer`、`stop` 均需上述 run 参数和各自的 `--id`。回答和追加说明从标准输入读取。例子中的 NEXT 是新 UUID。

```bash
printf '%s' '只处理本周变更' | device steer "${run[@]}" --id "$NEXT"
```

## 修改和恢复项目文本

`files.edit` 需要当前项目的 `--files`，不依赖 Shell。请先让模型读取文件。每次替换都要单独审批，检查相对路径、原文和新文，确认无误后再批准。工具只处理当前用户持有、有写权限的普通 UTF-8 文本，原文和新文分别不超过 32 KiB，实际还受工具参数 JSON 大小限制。链接、特殊权限位、Linux 扩展属性和不安全路径均拒绝。审批或提问等待上限为 240 秒。

批准将替换整份文件。iOS 441 的审批卡不显示原文，请在执行电脑上打开所示路径核对，并展开操作详情查看新文及前后 SHA-256 摘要。若显示不全或无法核实，选择拒绝。原文件可以是空文件，审批理由会明确标出。新文不得为空或仅含空白、不可见字符。超限时拒绝此次操作，不截断后送审。

提交前重新检查授权、目录、文件身份、权限、时间和原始字节。两次提案基于同一版本时，先提交的一次生效，另一项须重新读取再提案。新内容只发布到没有其他文件占用的名称。若发布途中遇到崩溃或名称被其他进程占用，请检查项目中对应的隐藏目录 `.floe-<审批 ID>/original` 和私有恢复记录，保留冲突文件，避免直接覆盖。

执行机在私有状态目录写入 `<审批 ID>.revision.json`，含原文、相对路径、运行 ID 与前后摘要。记录创建在发布前，仅凭它存在无法确认落盘成功。用下列本机命令查看已确认修改的 `edits[].approval` 并导出原文。

```bash
device inspect --task "$TASK" --run "$RUN"
device export-revision --approval "$APPROVAL"
```

导出会核验原文摘要，并在同一状态目录新建 `<审批 ID>.original.txt`，已存在时拒绝覆盖。两种文件权限均为 0600，仅本机用户可用。项目远端不能通过文件工具或结果接口读到状态目录。撤权会停止对端访问，本机恢复材料仍由执行机用户保管。恢复时先比较当前文件与记录中的修改后摘要，确认没有后续变更，再用本机编辑器手动合并。请勿分享状态目录。

## 常驻任务与恢复

同一服务最多同时执行两项任务。一个任务等待时另一个可继续，两项都在等待时，新任务排队，仍可查状态或取消。模型和工具循环最长一小时。用 `device tasks` 查本机任务的 id 和 run，分别填入 TASK 和 RUN。

```bash
device inspect --task "$TASK" --run "$RUN" --after "$CURSOR"
device cancel-local --task "$TASK" --run "$RUN" --id "$NEXT"
```

首次检查省略 `--after`，以后使用上次检查的 nextCursor。inspect 返回阶段、原因、工具记录和输出。仅当 resultAvailable 为 true 时有完整结果，失败或中断时输出可能只有一部分。取消沿用同一操作 ID 查询原回执，等待终态再确认已停止。服务重启后，未派发的队列可继续，已派发的任务标成 interrupted，使用原任务、运行 ID 和游标检查进度及本机文件。不会自动重放可能已经发生的操作。当前不包含桌面工作台、完整技能与历史同步。

### 在执行机核对项目变更

用 `device list` 查当前授权的 peer、project 和 grantID。以下 PEER 指获授权的对端。命令只读，每页最多十项任务，若 hasMore 为 true，下一页的 offset 增加 10。

```bash
device changes --peer "$PEER" --project "$PROJECT" --grant "$GRANT" --offset 0
```

逐项查看 changes 和 unknownEffects。只有当前文件的身份、时间、权限和摘要均与写入记录一致，而且原文备份与该路径、项目、运行和前后摘要相符，才会显示 `matches=true`。这是检查当时的状态。新建文件没有原文备份。旧记录即使摘要相同也可能缺少文件身份（noRecordedIdentity）。若文件已变、更换、缺失、含链接、备份校验失败或记录不完整，请保留现场，核实后再手动合并。命令不会删除新文件、写回原文或覆盖后续修改。此处只统计该授权下已记录的工具操作，不扫描整个项目的其他变更。

### 中断后由执行机用户确认续办

```bash
original=(--task "$TASK" --run "$RUN")
device resume-local "${original[@]}"
```

原运行仍在排队、执行、等待或停止时只显示当前进度。仅限未请求停止的 interrupted 任务续办。请先查看 review 中的原请求、部分输出、已完成步骤、文件状态、未处理输入数、未知副作用及模型地址。legacyIncompleteHistory 表示历史记录可能不全。不要根据部分结果推断操作成功。若决定继续，手动取本次 reviewDigest 作为 REVIEW，使用新的操作 UUID，输入这次要完成的具体指令。

```bash
op=$(cat /proc/sys/kernel/random/uuid)
printf '%s' '读取当前文件，说明哪些步骤已经完成、还缺什么' |
  device resume-local "${original[@]}" --confirm "$REVIEW" --id "$op"
device inspect --task "$NEW_TASK" --run "$NEW_RUN"
```

确认有效期为 240 秒。重新预览使上一份确认失效。确认和实际派发时会重新校验原授权、模型配置、任务和已记录的变更。回执中的 conversationID、runID 分别填入 NEW_TASK、NEW_RUN。确认回复丢失时，先对原运行再次执行不带确认的命令查回执。同一确认以同一 ID 和相同指令重试只返回原回执。每个中断运行最多续办一次。原任务和游标保留，新任务的 source 指向原运行。可用新任务和运行 ID 执行 `cancel-local`。

续办由本机服务执行，只允许生成答复及在原文件权限内列出、读取项目文件。配置的模型会收到新指令、有限的原请求和部分输出、工具状态与变更摘要，以及它读取的内容。旧审批、排队输入、写入和 Shell 均不重放。新指令、进度、回执和结果不向配对设备开放。原授权失效后，本机也不能通过这些任务命令再读取相关内容。iOS 441 和 Android b05 支持查看原运行进度，无法发起这项本机续办。

## 开发验证

`python3 -IB Scripts/test-continuation.py "$BUNDLE"` 使用两个真实进程和合成模型，覆盖中断、并发确认、版本检查、禁止写入和新旧任务隔离。

`python3 -IB Scripts/test-device.py -v` 跑公共向量与权限测试。指定 FLOE_TEST_ENGINE 为共享核心绝对路径可运行模型工具循环，指定 FLOE_TEST_SHELL=1 可测试隔离 Shell。用 `python3 -IB Scripts/test-flow.py "$BUNDLE"` 验证两个进程和合成提供方，在 Linux 上用 `python3 -IB Scripts/test-resident.py "$BUNDLE"` 验证并发审批、修改和恢复、慢连接、撤权、强杀及原机重启。用 `python3 -IB Scripts/test-link.py "$BUNDLE" --rounds 20` 验证四进程回环断线切换。主机和对端均绑定回环。公网链路和移动设备需另行验证。
