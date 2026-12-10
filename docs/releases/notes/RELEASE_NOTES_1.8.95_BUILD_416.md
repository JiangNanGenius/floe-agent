# Floe Agent 1.8.95 (416)

## English

- Linux startup diagnostics show where startup stopped, including image verification, boot, and console negotiation.
- Floe can retry a brief console interruption early in Linux startup after the previous instance stops, using the existing disk.
- SSH host verification, commands, and interactive shells use the same connection time limits. Floe can retry a temporary interruption before authentication and reuse an already authenticated jump host.

## 简体中文

- Linux 启动诊断会显示失败发生在哪个阶段，包括镜像校验、客机引导和控制台握手。
- Linux 启动早期遇到短暂的控制台断开时，Floe 可在上一实例退出后复用原磁盘重试一次。
- SSH 主机验证、命令和交互终端统一采用连接时限。Floe 可在认证前遇到临时中断时重试，并复用已认证的跳板。
