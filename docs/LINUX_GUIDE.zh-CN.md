<!-- docs-updated: 2026-12-24 -->
# 选择 Linux 运行环境

[English](LINUX_GUIDE.md) · [公开下载](PUBLIC_DOWNLOADS.zh-CN.md)

截至 2026-12-24，公开下载清单中没有可核实的独立 Linux 桌面或命令行安装包。下面介绍已发布客户端中的 Linux 环境。移动端运行组件和镜像仅供对应应用使用。

## 1. 确定任务在哪运行

- **iPhone 或 iPad**　从[使用手册](USER_GUIDE.zh-CN.md)进入本地终端与 Linux 章节。按提示准备共享运行环境，回到目标任务确认工作区。
- **Android**　按[安装指南](ANDROID_GUIDE.zh-CN.md)安装 Full APK，再完成运行组件准备。在目标项目打开终端，等首次同步结束。
- **Windows 11 x64**　[公开预览版](WINDOWS_GUIDE.zh-CN.md)使用 WSL 时需要已安装的发行版。在 PowerShell 运行 `wsl --list --verbose`。没有列出发行版时，先按本机管理要求完成配置。
- **Mac**　[Mac 版](MAC_GUIDE.zh-CN.md)直接运行本机命令。要求 Linux 的项目要先确认目标主机和路径。

## 2. 只读检查

在目标环境的终端逐行执行。uname 显示系统与架构，pwd 显示当前目录，ls 列出文件名。

```sh
uname -sm
pwd
ls -A
```

如果要处理的文件不在列表里，先核对项目和挂载目录。Android 上等文件同步完成，Windows 上确认已进入所选 WSL 发行版。在路径与预期一致前不要运行写入命令。
