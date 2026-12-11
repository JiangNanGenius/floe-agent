# Floe Agent 1.8.97 (418)

## English

- Fixed a shared Linux startup stall. Floe can start the kernel directly from the verified image and reuse the existing virtual disk.
- Settings shows the startup phase and elapsed time when a start fails. Floe can try compatibility startup with the same disk and resource settings.

## 简体中文

- 修复共享 Linux 启动可能长时间卡住的问题。Floe 可直接启动已校验的 Linux 内核，继续使用已有虚拟磁盘。
- 设置会显示启动进度，失败时可查看最后的阶段和用时。需要时，Floe 会沿用原磁盘与资源设置尝试兼容启动。
