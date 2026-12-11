# Floe Agent 1.8.98 (419)

## English

- The shared Linux environment loads file-system drivers alongside device initialization. Linux commands also benefit from faster instruction fetch and fewer processor handoffs.
- Setup, kernel, driver, disk and readiness progress appear when a task starts Linux and when you start it manually. Settings keeps a copyable log of the latest startup.
- Settings now offers an optional Linux prestart when Floe opens. It uses the installed image and is off by default.
- Long-running SSH jobs retain their running status while Floe waits. The original task uses the verified result when that same remote job finishes.

## 简体中文

- 共享 Linux 将文件系统驱动与设备初始化并行加载。改进指令读取和处理器调度，启动后的 Linux 命令也能受益。
- 首次调用或手动启动 Linux 时，会显示准备、内核、驱动、磁盘和就绪确认进度。「执行环境」保留可复制的最近一次启动日志。
- 「设置 → 执行环境」新增打开 Floe 时预启动 Linux 的选项。该选项默认关闭，使用已安装的镜像。
- SSH 长任务在等待时显示仍在执行。远端同一任务完成后，Floe 按核实的结果更新本轮状态。
