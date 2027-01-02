# Floe Linux 1.1.7

在 Linux 终端执行本地任务、连续对话和查询历史。此版本以操作系统账户为信任边界。普通 CLI 不启动监听，也不依赖桌面环境。

带设备组件的包另含常驻服务、可选 GTK 4 桌面和 WebUI。初次安装请按[设备与项目任务](DEVICE.md)初始化、配置模型和授权工作台项目，再运行 `floe-linux desktop`。左下齿轮打开「通用」，可控制 WebUI。无屏机器首次启动常驻服务会尝试自动开启本机 WebUI，显式关闭后重启仍关闭。用 `floe-linux device --state-root "$HOME/.local/state/floe-linux" web status` 查看状态。

The standalone CLI needs no GUI or listener. The device bundle adds an optional GTK desktop and a loopback WebUI backed by the same resident service. See [Devices and project tasks](DEVICE.md) for setup, pairing and SSH access.

## 运行

下载与你的系统和架构匹配的一个包及其同名 .sha256 文件，放入同一个空目录。桌面包已含 CLI。保留完整解压目录，系统需有 glibc、libstdc++、libcurl 和 CA 证书。下例用于 x86_64 命令行包，桌面包请将 cli 换成 desktop。

Choose one archive for your system and architecture and its matching .sha256 file. Desktop includes the CLI. Start in an empty directory and keep all bundled libraries together. The example uses the x86_64 CLI archive. For Desktop, replace cli with desktop.

```bash
bundle=floe-linux-cli-1.1.7-x86_64
sha256sum -c "$bundle.tar.gz.sha256" &&
tar -xzf "$bundle.tar.gz" &&
export PATH="$PWD/$bundle:$PATH" &&
"$bundle/floe-linux" --help
```

## 工作与数据目录 / Work and data folder

初始化设备组件后，在「设置 → 数据与存储 → 工作与数据目录」选择可写的上级目录，应用会在其中新建 `floe-linux`。请退出所有工作台窗口，重启设备服务，再打开桌面。未运行服务时，下次启动即可迁移。可以在迁移前取消，也可以迁回默认位置。

桌面、设备服务和 WebUI 共用的 `~/.local/state/floe-linux` 包含 `devices.sqlite3`、无项目会话及 PrivateTasks 文件、草稿、画布、偏好和设备身份。原来指向默认路径的启动命令无需修改。跨盘时原盘会保留 `floe-linux.backup-*` 备份。请像保护当前目录一样保护备份。目标必须位于授权项目之外，支持私有权限及本机套接字。已选项目、另行指定的 `--state-root` 及独立 CLI 工作区保持原位。

After device setup, open **Settings → Data & storage → Work and data folder**. Choose a writable parent outside authorized projects with no existing **floe-linux** subfolder. Quit all desktop windows, restart the device service if running, then reopen the desktop. You can cancel before the move or move back later. The database, conversations without projects, drafts, canvases, preferences and device identity move together. Keep existing service commands that refer to the default path. Protect the backup on the old drive after a cross-drive move. The destination must support private permissions and local sockets. Project folders, custom state roots and standalone CLI workspaces stay in place.

## 桌面文件和任务 / Desktop files and tasks

在有文件权限的本机项目中，使用「打开方式…」选择已安装的应用。完成编辑并保存后回到原任务，手动刷新文件。若提示文件有变化，请先保留未保存的编辑，再决定是否重读。选择外部应用会将文件路径交给它，后续访问由该应用和系统管理。只读或远程原件不能直接交接，请先按权限另存本地副本。

In an authorized local project, use **Open With…** to choose an installed app. Save your changes there, return to the task and refresh the file manually. If the file changed, keep a copy of any unsaved edits before reloading. The selected app receives the file path and uses its own system access. For remote or read-only originals, save an authorized local copy first.

在预览中另存编辑副本后，可用「定位原件和副本」回到所在文件夹，分别核对两份文件。用桌面包的 `device result --output` 保存结果时，如果提示目标已创建但清理或核对出错，请先检查目标文件，不要覆盖或重复获取。

After saving an edited copy from the preview, choose **Locate original and copy** to check both files in their folder. If the desktop bundle’s `device result --output` reports that the destination was created but cleanup or verification failed, check the destination first. Do not overwrite or fetch it again.

在任务中心的全部任务下，可只读查看已授权的项目跟进。已受理的请求若暂时无法刷新，请先查看原任务的进度，避免重复提交。

In Task Center, open **Project Follow-ups** under All Tasks to review authorized follow-ups in read-only mode. If progress cannot refresh after acceptance, check the original task before submitting again.

在设置中关闭技能详情后，如果刷新超时或连接中断，仍有本机访问权限时会保留上一次的只读列表。请点「刷新失败 · 重试」，再打开或更改技能。系统 XTerm 具有额外文件权限或无法核实权限时，工作台不会启动它。

If the skill list times out or loses its connection after you close a detail view, Settings keeps the previous list read-only while local access remains available. Choose **Refresh failed · Retry** before opening or changing a skill. The workbench will not start XTerm if it has elevated file privileges or its privileges cannot be verified.

## 来自设备的任务 / Tasks from Devices

在桌面任务中心的全部任务中打开“来自设备的任务”，可查看本机记录的最近 200 个仍有权查看的任务。打开任务可核对进度、受阻原因或结果预览。如需处理待审批事项，请在发起设备上打开原任务。此处无法批准或重发任务。

In the desktop task center, open Tasks from Devices under All Tasks to review up to 200 recent tasks recorded on this computer that you can still access. Open a task to see its status, the reason it was blocked, or a result preview. For pending approvals, open the original task on the initiating device. This view cannot approve or resubmit a task.

## 手动升级 / Manual upgrade

两种包都保留 `floe-linux probe --mode bridge` 和 `floe-linux bridge digest --mode bridge --input <路径>`。只用这两条命令无需开启服务。升级前停止使用旧目录的任务和定时调用，保留旧程序、脚本、原工作区与状态目录。核对新包的版本及探测结果，再将原命令指向新目录。执行模式继续指定原来的 `--state-root`、`--workspace` 和 `--owner`。已有设备服务请选 Desktop，先读 DEVICE.md，切勿用 CLI 包覆盖它。不会自动迁移或合并历史。

Both archives keep the two bridge commands above. They do not need a service. Pause scheduled invocations and let tasks finish. Keep the old installation, scripts, workspace and state. Check the new version and probe before switching the command path. Keep the same execution root, workspace and owner. For an existing device service, choose Desktop and read DEVICE.md before switching. Do not replace a device installation with CLI. History is not migrated or merged automatically.

以下 Bash 示例以同一用户运行。状态目录必须是本人拥有的 0700 目录，不能与工作区相同或相互嵌套。初始化只创建末级目录，不更改现有权限。每个状态目录同一时间运行一个任务。

```bash
mkdir -p "$HOME/floe-work"
state=(--mode execution --state-root "$HOME/.floe-state")
scope=("${state[@]}" --workspace "$HOME/floe-work" --owner "$(id -un)")
floe-linux task init "${state[@]}"
floe-linux task run "${scope[@]}" --summary --max-depth 4 --output reports/first.json
floe-linux task run "${scope[@]}" --command 'printf "Hello from %s\n" "$FLOE_WORKSPACE"'
floe-linux task list "${state[@]}" --limit 5
floe-linux bridge digest --mode bridge --input "$HOME/floe-work"
```

- `--summary` 按文件计算 SHA-256。达到文件数、深度限制或跳过链接时查看 `isComplete`、`omittedCount` 和 `omittedCountIsLowerBound`。导出只创建新文件。Bridge 摘要遇到链接、特殊文件或读取错误会失败。目录清单 v2 包括空目录。结果反映扫描时的观察，扫描期间请避免移动或替换目录。
- `--command` 由当前账户在工作区内启动 /bin/sh。**工作目录不是沙箱**，只运行自己确认的命令。环境仅传递固定 PATH、LANG、TERM 和 FLOE_TASK_ID、FLOE_RUN_ID、FLOE_WORKSPACE。标准输入关闭。两路输出各限 16 MiB。可用 `--command -` 读取标准输入中的命令。不要把密钥放进命令、提示词、日志或任务名称。
- 超时默认 300 秒，`--timeout` 接受 1 至 86400 秒。取消、超时、SIGINT 或 SIGTERM 会停止同组进程。另建会话、主动脱离进程组的程序和宿主遭 SIGKILL 不受此保证。不要用它启动守护进程。强制中断后先检查外部影响。
- `probe --mode bridge` 与 `probe --mode execution` 分开列出入口。Bridge 不打开任务状态。状态目录包括明文会话、输出和日志，请保护好文件权限。`--owner` 是任务标签，不能隔离同一系统账户下的用户。

## 离线工具箱 · Offline toolbox

桌面打开「空间 → 工具箱」，无需启动设备服务或配置模型。计算器支持括号、乘方、常用科学函数和角度或弧度。计算后点「换算」带入结果，点本次窗口内的历史算式可复用。存储容量按十进制 MB 和二进制 MiB 分开。文本结果可复制，或点「用作输入」后撤销。输入限 256 KiB，结果超过 16384 字符只显示预览，可复制全文。

两种解压包均附带独立的 `floe-tools` 命令，只需 Python 3.11+，原有 CLI 的依赖不变。带设备组件的包还可用 `floe-linux tools`。文本通过标准输入读取，保留换行。JSON 超限、重复键或格式错误时不会改写原稿。文本编码按 UTF-8 处理，URL 按单个组件处理。

```bash
printf '2+3*4' | floe-tools calc
floe-tools units
printf '1.5' | floe-tools convert h min
printf '1' | floe-tools convert MiB B
printf '{"b":2,"a":1}' | floe-tools text sort
printf '中文+\n' | floe-tools text url-encode | floe-tools text url-decode
floe-tools sha256 ./sample.bin
floe-tools sha256 ./sample.bin --check < SHA256SUMS
```

文件校验仅流式读取用户选中的本地普通文件。可输入裸 SHA-256、GNU 或 BSD 清单。清单只按文件名匹配，多个同名条目会报错，不读取清单中的其他路径。命令行按 Ctrl+C 取消，退出码 0 表示完成或匹配，1 表示不一致，2 表示输入或文件错误。

Open **Space → Toolbox** on the desktop or run **floe-tools** with Python 3.11+ in either bundle. No model, GTK dependency for CLI, or device service is required. The device bundle also accepts **floe-linux tools**. Text commands preserve UTF-8 input including newlines. Use **Use as input** and **Undo** to reuse text. The desktop accepts 256 KiB and previews 16,384 characters. Copy retrieves the full result. Check one local file against a raw SHA-256 or a GNU/BSD list. Ambiguous basenames are rejected. Exit codes are 0 for success, 1 for mismatch and 2 for invalid input or file errors. Ctrl+C cancels verification.

### 可选二维码 · Optional QR codes

如需使用二维码，可自行通过发行版软件源安装 `qrencode`，再重新打开工具箱。系统提供 `/usr/bin/qrencode` 时才显示二维码入口和 `floe-tools qr`。默认纠错 M、倍率 8，输入最多 1024 字节，PNG 边长不超过 4096 像素。请另存为新文件。不会自动安装组件。

Install your distribution’s `qrencode` package to enable **QR code** and `floe-tools qr`. Reopen the toolbox after installation. UTF-8 input comes from stdin. The defaults are M and 8×. Use a new local PNG filename. Input is limited to 1024 bytes and images to 4096 pixels per side.

```bash
floe-tools qr --level M --scale 8 --output ./code.png < message.txt
```

## 离线查找供应商和模型 · Offline provider lookup

```bash
floe-linux providers --human
floe-linux providers --search "深寻" --human
floe-linux providers --api anthropic --human
floe-linux providers --provider deepseek --compact
```

两种包共用同一份公开目录。查询不需要状态目录，不读取工作台配置、不联网。默认输出 JSON 数组，未命中返回 `[]`。用 `--human` 查供应商 ID，配合 `--provider ID` 查看模型列表。可按别名、域名或模型 ID 搜索。仅列出当前 CLI 支持的 Chat Completions 和 Anthropic Messages。将需要的完整地址和模型 ID 传给 `chat`，不会自动切换配置。目录不验证账户权限，仍可手填目录外的模型。

Both packages use the same public source. This offline lookup needs no task state or workbench settings. JSON is the default, with `[]` for no matches. Use `--human` to find a provider ID, then add `--provider ID` to list models. Search by alias, domain or model ID. Only Chat Completions and Anthropic Messages are listed. Pass the full endpoint and model ID to `chat` yourself. Lookup does not check account access or change configuration. Custom IDs remain supported.

## 对话

预先配置 FLOE_MODEL、FLOE_ENDPOINT 和服务所需的 FLOE_API_KEY。通过进程环境注入密钥，程序不保存凭据。仅使用可信完整接口 URL，例如自管服务的 https://example.org/v1/chat/completions 或 http://127.0.0.1:8080/v1/chat/completions。仅回环 IP 允许 HTTP。拒绝重定向、URL 凭据和查询参数。显式 `--model`、`--endpoint` 优先，切换服务前请同步切换密钥。

```bash
floe-linux chat "${scope[@]}" --interactive
printf '%s' '解释上一段文字' | floe-linux chat "${scope[@]}" --prompt - --stream
floe-linux chat "${scope[@]}" --resume "$RUN" --prompt '请再精简一些'
```

默认使用 OpenAI Chat Completions 兼容流，Anthropic Messages 使用 `--api anthropic` 和完整 messages 地址。交互模式逐行发送，支持 `/history`、`/resume UUID`、`/new`、`/quit`。单次模式也可用 `task run --prompt`。服务必须发送完整的 SSE 文本结束事件。流式 JSON Lines 的 delta 只代表增量，最后一条 receipt 确认是否成功。失败时不会把片段当成完整回复。

续聊用上一次成功的运行编号，保留 taskID 并分配新 runID。仅复用校验通过且标签、工作区、接口、协议和模型相符的文本记录。只传入明确输入及所选历史，不自动读取项目或执行工具。每个输入最多 256 KiB，会话最多 64 轮，请求体最多 2 MiB，响应流最多 8 MiB，回复最多 1 MiB。

## 脚本与恢复

将 RUN 设为回执中的 run.runID，对话使用 receipt.run.runID。任务进行期间可在另一终端通过 status 的 tail.run 获取 runID、leaseID 和 epoch。可加 `--compact` 输出单行 JSON。

```bash
floe-linux task status "${state[@]}"
floe-linux task events "${state[@]}" --run "$RUN" --after 0 --follow
floe-linux task wait "${state[@]}" --run "$RUN" --timeout 60
floe-linux task results "${state[@]}" --run "$RUN" --body
floe-linux task logs "${state[@]}" --run "$RUN" --stderr
floe-linux task cancel "${state[@]}" --run "$RUN" --lease "$LEASE"
```

- events 使用状态目录的全局 sequence，断线后传入最后收到的序号。wait 超时只停止等待。list 支持按 `--owner`、`--workload`、`--task` 筛选。results 默认返回经日志校验的完整结果，`--body` 单独输出结果 JSON。logs 输出命令的原始 stdout 或 stderr，成功执行的捕获文件会核对摘要，失败或取消时只供排查。原始字节可能含终端控制符。
- 仅对失去持有者的 stale 任务，在人工核对影响后使用 `task recover`，传入与 cancel 相同的参数并加 `--epoch N --reason TEXT`。恢复标为失败且副作用未知，不会自动重跑或覆盖已有结果。有效的历史整体回滚无法靠本地日志链检测。
- 启动或等待时，0 表示正常，8 表示任务失败，124 表示超时，130 表示取消。参数、模式、目录、日志、失主、占用、未找到、目标存在、取消拒绝、内部错误和输出可能已落盘对应 2、3、4、5、6、7、9、10、11、12、13。查询命令成功读取失败记录仍可返回 0。

## 定时执行

由自己的 cron 或 systemd 定时调用相同的 task run 命令。CLI 不安装后台计时器。为每份计划固定一个 UUID，在修改计划内容时使用新编号。预览使用与 macOS 共享的日历规则，实际执行在状态目录租约下去重。

```bash
plan=(--schedule 0A6AAF58-58AB-43E4-AE25-3B3B44420B36 --cadence daily --at 2026-12-23T09:00:00+08:00 --timezone Asia/Shanghai)
floe-linux task schedule "${state[@]}" "${plan[@]}"
floe-linux task run "${scope[@]}" "${plan[@]}" --summary
```

支持 once、daily、weekly 及 interval，后者需 `--interval` 秒数。起点按 ISO 8601 指定，日历时区默认 UTC。未到首次时间只返回下次触发时间，错过多次时仅处理最近一次。已领取的同一触发实例不重跑，包括失败实例。计划编号也是 taskID。计划本身保存在调用方，日志不存可重放命令。不可与续聊同时指定。

## 源码构建

从包含 FloeAgent 的完整仓库进入 FloeLinux。需要 Swift 6.2 或以上、Linux 编译工具、Python 3、Git 和已固定的依赖。打包还需要 patchelf 和 binutils。

```bash
bash Scripts/verify-upstream.sh
swift test --jobs 6 --force-resolved-versions
python3 Scripts/test-cli.py .build/debug/floe-linux
bash Scripts/package-linux.sh /path/to/output
```

单参数打包保持原文件名。使用 `bash Scripts/package-linux.sh --release-names /path/to/output` 时，脚本根据是否传入非空的 `FLOE_DEVICE_BIN` 为压缩包、顶层目录和校验文件使用 desktop 或 cli 名称。两种包内的命令仍叫 `floe-linux`。

The single-argument packaging command keeps the original names. With `--release-names`, a nonempty `FLOE_DEVICE_BIN` selects desktop names for the archive, its top-level directory and checksum file. Otherwise the script uses cli names. Both expose `floe-linux`.

脚本测试使用独立临时目录和回环模型服务，不需要真实密钥。共享部分包括任务与调度类型、摘要、模型协议和 SSE 解析。设备组件复用共享 Agent 核心并提供受限项目工具。普通 chat 仍为纯文本。系统授权、技能市场、工作台编辑和完整历史同步仍未对齐。

## 小型服务器与一次性模型验收

可用 `FLOE_BUILD_JOBS=2 bash Scripts/package-linux.sh /path/to/output` 降低打包并发。推荐将编译与模型验收分开，编译容器断网，独立验收容器只挂载只读的程序包和测试脚本。模型验收容器使用普通用户、独立 /dev/shm、无交换空间、无日志驱动和自动删除。测试时只连接已确认的服务，不转发 SSH 代理。

`Scripts/model-smoke-once.py` 需要 Linux 和 Python 3。该脚本只发送固定的连通性问题，不接收业务数据。密钥由本地凭据管理工具每次通过非交互管道提供一行，不能通过参数、远端文件、容器环境选项或终端粘贴提供。不要打开命令跟踪。将下面的 shell 函数放在本地，从本地凭据工具直接将标准输出管道接到该函数。远端容器内的 `/app` 为只读解压目录，示例地址、模型和 SSH 别名需要替换为本次授权的对象。

```bash
run_floe_provider_check() {
  ssh -T floe-test 'docker exec -i --user 65534:65534 floe-check python3 /app/Scripts/model-smoke-once.py /app/floe-linux --endpoint https://example.org/v1/chat/completions --model example --timeout 45'
}
```

脚本拒绝终端、常规文件输入、继承的 FLOE_API_KEY 和 root 身份。它仅为本次 CLI 子进程设置 FLOE_API_KEY，禁用核心转储，丢弃服务原文和命令输出。任务状态、工作区和 HOME 均位于 /dev/shm 的独立临时目录。正常、失败、超时及可捕捉的中断均清理目录并检查。退出时只有状态码和清理状态。每次用完还须销毁本次容器并检查残留，包括强制终止和断连后的情况。脚本无法阻止管理员读取运行中进程的内存，也无法验证服务商的底层快照。优先使用短期、限额且可吊销的测试密钥。如只需验证协议和清理，可直接运行 test-cli.py，使用现场生成的随机值和回环服务。
