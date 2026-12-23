# 在 Linux 主机上运行并找回一次目录摘要

[English](LINUX_CLI.md) · [桌面操作](DESKTOP_WORKFLOW.zh-CN.md)

> **下一版开发说明**　本节适用于已安装 floe-linux 的 Linux 主机，暂不提供独立安装包链接。

## 先确认终端里有什么

在 Linux 主机的 Bash 中执行以下命令。它们只查找程序和帮助。

```bash
command -v floe-linux
floe-linux help task run
floe-linux help task list
```

第一行应返回可执行程序的位置。若没有输出，先查交付包说明和 PATH。移动端的 Linux 环境、Windows 的 WSL 和 Linux 桌面都不能证明这台主机上有此命令。不要把移动端客体镜像、源码包或运行时当作 CLI 安装程序。

## 用一份文件试跑

选择尚未使用的练习目录。以下示例会在自己账户下创建文件，只扫描示例工作区。状态保存在另一个目录。若路径已存在，请先统一换成新名字。若创建失败，停下检查目录。摘要不需要模型、密钥或设备服务。

```bash
mkdir "$HOME/floe-guide-work" &&
  printf '%s\n' 'Pine Grove' > "$HOME/floe-guide-work/brief.txt"
state=(--mode execution --state-root "$HOME/.floe-guide-state")
scope=("${state[@]}" --workspace "$HOME/floe-guide-work" --owner "$(id -un)")
floe-linux task init "${state[@]}"
floe-linux task run "${scope[@]}" --summary
floe-linux task list "${state[@]}" --limit 5 --human
```

等前台命令结束，在最近记录中按时间确认这次运行，复制运行 ID。若列表为空，先检查状态目录，不要反复执行。想边运行边查看，可在第二个终端输入下列完整命令。

```bash
floe-linux task status --mode execution --state-root "$HOME/.floe-guide-state" --human
```

## 断线后读回同一次运行

回到原 Bash 窗口。若窗口已关闭，先重新执行上面的 `state=(...)` 那一行。先单独运行下面一行，提示出现后粘贴运行 ID 并回车。

```bash
read -r -p 'Run ID: ' RUN
```

查看事件并等待最多 30 秒。

```bash
floe-linux task events "${state[@]}" --run "$RUN" --after 0
floe-linux task wait "${state[@]}" --run "$RUN" --timeout 30
```

重连时把 `0` 换成最后收到的 `sequence`。等待返回 124 表示等待超时，任务仍可能在运行。先查状态。运行完成后用以下命令读回结果。确认运行 ID 与刚才一致，再检查目录摘要。

```bash
floe-linux task results "${state[@]}" --run "$RUN" --body
```

- **脚本输出**　`task list`、`task status` 默认输出 JSON。单行用 `--compact`。手动查看用 `--human`，两者不能同时使用。
- **任务失联**　先查原进程、文件和外部操作。仅在确认状态为 `stale` 时查看 `floe-linux help task recover`。恢复会将失联运行记为失败，不会自动重跑。
- **交互对话**　另行配好模型和服务后，回到保留 `scope` 的窗口，执行 `floe-linux chat "${scope[@]}" --interactive`。用 `/history` 查看对话记录，用 `/resume UUID` 续聊。替换为对话自己的 ID，别用目录摘要的 ID。用 `/quit` 退出。请勿在命令里填写密钥。
