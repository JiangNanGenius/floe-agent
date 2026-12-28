<p align="center"><strong>Floe Agent · 用自己的模型，把想法做成能打开、能修改的文件。</strong></p>

**在 iPad 上做一张可勾选的工作坊清单。** 让 Floe 把时间和材料写进一个离线网页。勾选纸张和画笔，看看计数有没有变成 2。再让它给原来的网页加一个重置按钮。

[跟着做一遍](#看看-floe-如何工作) · [选择安装版本](#开始使用) · [在 Mac 上用](docs/MAC_GUIDE.zh-CN.md) · [安装 Windows 版](docs/WINDOWS_GUIDE.zh-CN.md) · [安装 Linux 版](docs/LINUX_GUIDE.zh-CN.md)

<p align="center">
  <a href="https://www.floe-agent.com/features?utm_source=github&amp;utm_medium=referral&amp;utm_campaign=readme_demo_zh#film"><img src="docs/images/showcase/floe-zh.jpg" width="100%" alt="Floe Agent · 你的模型，你的文件，你的设备。iPad 手记中打开的周末创作工作坊简报"></a>
</p>
<p align="center"><a href="README.md">English</a> · <a href="https://www.floe-agent.com/?utm_source=github&amp;utm_medium=referral&amp;utm_campaign=readme_zh">floe-agent.com</a> · <a href="https://www.floe-agent.com/releases?utm_source=github&amp;utm_medium=referral&amp;utm_campaign=readme_zh">版本与更新</a> · <a href="docs/README.md">文档中心</a></p>

<p align="center">
  <a href="https://apps.apple.com/app/id6801209053"><img src="docs/images/install/app-store.svg" alt="从 App Store 获取 Floe Agent 正式版" width="144" height="56"></a>
  <a href="https://altdirect.app/?url=https%3A%2F%2Fraw.githubusercontent.com%2FJiangNanGenius%2Ffloe-agent%2Fmain%2Ffeather.json"><img src="docs/images/install/self-signing-zh.svg" alt="自签名商店：Feather 与 AltStore" width="144" height="56"></a>
  <a href="https://discord.gg/qRJJAV8hzT"><img src="docs/images/install/discord-zh.png" alt="加入 Discord 社区" width="144" height="56"></a>
</p>

[安装](#开始使用) · [功能](#主要功能) · [指南](#文档导航) · [构建](#从源码构建) · [反馈](#贡献与许可证)

## 看看 Floe 如何工作

Floe 是开源 AI 工作台。先[连接能调用工具的模型](docs/SHARED_GUIDE.zh-CN.md)，在 iPad 上新建任务，选一个空项目。这个练习无需安装 Linux。

1. **生成网页。** 发送「在当前目录创建 `index.html`，写上周六上午 10 点的创作工作坊。纸张、画笔、水杯各做一个复选框，顶部显示已备齐的数量。所有内容放在这一个文件里，离线也能用。」
2. **检查结果。** 从任务文件打开 `index.html`，切到预览，勾选两项。计数应为 2。如果只收到代码，检查当前模式是否允许写文件，再请 Floe 保存到项目。
3. **改同一份文件。** 发送「给原网页加一个重置按钮，保留三项材料」。重新打开预览，勾选两项再点重置。三个复选框都应取消勾选，计数回到 0。

**下次继续。** 在 iOS / iPadOS 的 [GitHub 1.9.23 自签版](https://github.com/JiangNanGenius/floe-agent/releases/tag/v1.9.23) 中，从「任务中心 → 文件任务」按类型找回对话。想先规划发布，可以在设置中开启「主动助理（Beta）」，让它跟进项目里的 `Notes.md`。添加 `- [ ] 为工作坊网站制定上线计划`，在「活动」中查看步骤和验收方法。点「按计划新建任务」，核对项目和请求后再发送。

**在 Android 上保存成果。** 1.0.38 版可从成果卡选择「加入当前项目」，指定目录和文件名。原文件会保留。

[**观看观星网站演示 · 0:45**](https://www.floe-agent.com/features?utm_source=github&utm_medium=referral&utm_campaign=readme_demo_zh#film) · [在 Bilibili 观看](https://www.bilibili.com/video/BV1mA4x6nETP/) · [YouTube 英文解说 · 中文界面](https://www.youtube.com/watch?v=nwesxhIiXuw) · [官网交互功能演示](https://www.floe-agent.com/features?utm_source=github&utm_medium=referral&utm_campaign=readme_zh)

演示录制于 iOS/iPadOS。Android 的具体流程与限制见[独立使用指南](docs/ANDROID_GUIDE.zh-CN.md)。

## 开始使用

**在电脑上，直接用 Floe Agent。** 选择 Mac 统一版、Windows 11 x64 版或 Linux x86_64 桌面版。连接模型，打开项目，就能对话、处理文件和运行命令。

在[版本中心](https://www.floe-agent.com/releases?utm_source=github&utm_medium=referral&utm_campaign=readme_zh)查看移动端与伴随程序的历史版本。

| 产品 | 安装与介绍 | 使用前了解 |
| --- | --- | --- |
| **Floe Agent · iOS / iPadOS** | [App Store](https://apps.apple.com/app/id6801209053) · [GitHub IPA 1.9.23 (451)](https://github.com/JiangNanGenius/floe-agent/releases/tag/v1.9.23) | iOS / iPadOS 26+。商店版依地区更新。GitHub IPA 需自行签名，功能可能先于商店版提供。 |
| **Floe Agent · Android** | [1.0.38 (147) Full APK](https://github.com/JiangNanGenius/floe-agent/releases/tag/android/v1.0.38) · [安装指南](docs/ANDROID_GUIDE.zh-CN.md) | Android 9+ ARM64。首次安装或从构建 145 升级，选文件名以 `full-arm64-v8a.apk` 结尾的完整包。 |
| **Floe Agent · Mac** | [1.11.40 (70) DMG](https://github.com/JiangNanGenius/floe-agent/releases/tag/floe-mac-v1.11.40) · [使用指南](docs/MAC_GUIDE.zh-CN.md) | Apple 芯片，macOS 15+。打开项目后可直接使用本机终端。 |
| **Windows 11 x64** | [1.0.2 正式版](https://github.com/JiangNanGenius/floe-agent/releases/tag/floe-windows-v1.0.2) · [安装指南](docs/WINDOWS_GUIDE.zh-CN.md) | 应用内更新需确认安装。手动安装选 Setup EXE，无 Authenticode 签名，请先核对来源和 SHA-256。 |
| **Linux x86_64** | [1.1.4 桌面版与 CLI](https://github.com/JiangNanGenius/floe-agent/releases/tag/floe-linux-v1.1.4) · [下载与校验](docs/LINUX_GUIDE.zh-CN.md) | 设备协作选桌面版。手动升级，提供 SHA-256 校验，无独立签名。 |

**从手机跟进电脑任务（Beta）。** 在 [Mac](docs/MAC_GUIDE.zh-CN.md#device-sync) 或 [Windows](docs/WINDOWS_GUIDE.zh-CN.md#device-link) 上发起任务，按指南配对并授权手机，就能查看进度、回答问题。命令仍在电脑上运行。此功能与 iCloud 同步分开设置。

[按渠道核对功能和更新方式](docs/PUBLIC_DOWNLOADS.zh-CN.md)。

<details>
<summary>自签名商店：安装说明与软件源</summary>

点击「自签名商店」，在同一页面选择 Feather 或 AltStore，再按所用签名方式添加软件源并完成安装。

也可以手动复制软件源地址：

```text
https://raw.githubusercontent.com/JiangNanGenius/floe-agent/main/feather.json
```

[软件源与签名说明](docs/FEATHER_SOURCE.md)

</details>

**第一次使用**　先[连接模型](docs/SHARED_GUIDE.zh-CN.md)，再新建任务，选择一个空文件夹。试着说「把周五交初稿、周一复核整理成清单，保存为 plan.md」。打开文件核对两项日期，再让 Floe 加一列负责人。普通文件编辑可以独立使用。

| 我想做什么 | 从这里开始 |
| --- | --- |
| 在 iPad 上制作网页，或在 iPhone 上规划路线 | [第一个网页](docs/IOS_RECIPES.zh-CN.md) · [地图与多站路线](docs/IOS_RECIPES.zh-CN.md#地图与多站路线) |
| 升级 Mac 版，从一句话找回原文件 | [Mac 使用指南](docs/MAC_GUIDE.zh-CN.md) · [中断后接着做](docs/MAC_GUIDE.zh-CN.md#中断后接着做) |
| 在 Android 上配置工具或恢复连接 | [安装与更新](docs/ANDROID_GUIDE.zh-CN.md) · [检查任务环境](docs/ANDROID_GUIDE.zh-CN.md#检查任务环境) |

运行代码时，iOS/iPadOS 使用共享 Linux，Android 按项目管理 Linux，Mac 直接在本机执行。授权前先核对当前项目和命令的目标目录。

### [五个进阶专题 · 办一场工作坊](docs/WORKSHOP.zh-CN.md)

[下载练习包](https://www.floe-agent.com/docs/workshop.zip)，试着改一块展示牌、核对 24 人预算、剪一段 12 秒演示片，再找出评审稿里的两处错误。

[参数化 CAD](docs/CAD_WORKSHOP.zh-CN.md) · [Office 联合交付](docs/OFFICE_WORKSHOP.zh-CN.md) · [音视频剪辑](docs/MEDIA_WORKSHOP.zh-CN.md) · [远程开发](docs/REMOTE_WORKSHOP.zh-CN.md) · [多智能体协作](docs/AGENT_WORKSHOP.zh-CN.md)

### 跟着数据做一遍

[下载练习包](https://www.floe-agent.com/docs/field-report.zip)，用同一组数据走完下面的流程。

- [地图分析与论文交付](docs/FIELD_REPORT.zh-CN.md) · 用 SQL 找到超阈值站点，按分区统计，导出 GeoJSON，再用 Python 复算并排版 PDF。
- [定时复核与 MCP](docs/AUTOMATION_LAB.zh-CN.md) · 故意删掉一行，检查任务能否发现缺失数据，再接入快捷指令和自定义工具。
- [会议录音到提醒事项](docs/IOS_RECIPES.zh-CN.md#从会议原声追到提醒事项) · [原理图与 PCB 双向更新](docs/IOS_RECIPES.zh-CN.md#原理图与-pcb-怎样双向更新) · [Mac 跨项目检索](docs/MAC_GUIDE.zh-CN.md#同一句话出现在两个项目里怎样查到正确版本) · [Android 文件冲突](docs/ANDROID_GUIDE.zh-CN.md#73-两个应用都改过文件怎样保住两份修改)

## 主要功能

### 在设备上写代码，直接预览

在同一个任务中查看 AI 调用过的工具、生成的文件和 Git 改动。用设备端 Linux 运行 Shell、Python、Node.js 和本地网页服务。Linux 镜像需另行下载，软件包需支持对应架构。

<p align="center">
  <img src="docs/images/showcase/code-zh.jpg" width="49%" alt="编辑项目源码">
  <img src="docs/images/showcase/preview-zh.jpg" width="49%" alt="在本机预览网页">
</p>

[任务与工作空间](docs/USER_GUIDE.zh-CN.md#3-新建任务与选择工作区) · [Linux 与开发](docs/USER_GUIDE.zh-CN.md#9-本地终端与-linux-性能配置)

### 在手记里读，在 Office 里改

用 Apple Pencil 在 PDF 上做标注，选中一段内容向文档助手提问。回到工作区，继续编辑 DOCX、XLSX 和 PPTX。

<p align="center">
  <img src="docs/images/showcase/notes-zh.jpg" width="49%" alt="在手记中阅读 PDF">
  <img src="docs/images/showcase/office-sheet-zh.jpg" width="49%" alt="在工作区编辑预算表">
</p>

[手记](docs/USER_GUIDE.zh-CN.md#7-手记导入搜索与书写) · [Office](docs/USER_GUIDE.zh-CN.md#8-office编辑批注保存和重新打开)

### 更多工作台与工具

- **图纸与 3D** — 在 iOS/iPadOS 上编辑二维图纸与原生 3D 模型，通过作品助手继续修改，再展示或导出成果。 [二维图纸](docs/USER_GUIDE.zh-CN.md#14-工程图纸与图纸助手) · [3D 工作台](docs/USER_GUIDE.zh-CN.md#3d-模型统一工作台)
- **画布与媒体** — 在画布中组织素材，通过专用编辑器处理图像、视频与音频项目。 [画布与媒体](docs/USER_GUIDE.zh-CN.md#15-画布图像音视频)
- **语音与会议** — 口述草稿、进行语音对话，录制会议，通过所选服务转写并整理笔记。 [语音](docs/USER_GUIDE.zh-CN.md#16-语音输入与转录) · [会议流程](docs/IOS_RECIPES.zh-CN.md#从会议原声追到提醒事项)
- **技能与自动化** — 查找已审阅的技能，管理依赖与版本，连接已配置的 MCP 和自动化服务。 [网页版 Skill Hub](https://www.floe-agent.com/skills?utm_source=github&utm_medium=referral&utm_campaign=readme_zh) · [技能与 MCP](docs/USER_GUIDE.zh-CN.md#17-skillsmcp邮件与自动任务)

[空间与专用工作台](docs/WORKSPACES_GUIDE.zh-CN.md)还提供图示、音乐、LaTeX、GIS、电子设计、加工与打印准备等流程，按所选构建开放。**各平台、各版本的功能范围不同。** Android 的手机控制、自身 ADB、项目 Linux 与外部编辑器协作有独立说明，CAD/3D 预览与 iOS 原生建模编辑器分别介绍。

## 文档导航

先选择自己的平台；模型、任务与文件的共通操作放在共享指南中。

- **第一个成果** — [快速开始](docs/QUICKSTART.zh-CN.md) · [English quickstart](docs/QUICKSTART.md)
- **iOS / iPadOS** — [官网指南目录](https://www.floe-agent.com/docs/ios/zh.html?utm_source=github&utm_medium=referral&utm_campaign=ios_docs_readme_zh) · [完整手册](docs/USER_GUIDE.zh-CN.md) · [工作台教程](docs/WORKSPACES_GUIDE.zh-CN.md)
- **Windows 11 x64** — [安装、升级与文件任务](docs/WINDOWS_GUIDE.zh-CN.md)
- **Linux** — [桌面版、CLI、移动端运行环境与 Windows WSL](docs/LINUX_GUIDE.zh-CN.md)
- **Android** — [官网指南目录](https://www.floe-agent.com/docs/android/zh.html?utm_source=github&utm_medium=referral&utm_campaign=android_guide_readme_zh) · [Android 手册](docs/ANDROID_GUIDE.zh-CN.md) · [Android 9/10 USB 激活](docs/ANDROID_GUIDE.zh-CN.md#32-android-910电脑-usb-初始化)
- **共通操作** — [模型、任务与文件](docs/SHARED_GUIDE.zh-CN.md)
- **Mac** — [安装、打开项目与恢复任务](docs/MAC_GUIDE.zh-CN.md)
- **版本与安装** — [版本中心](https://www.floe-agent.com/releases?utm_source=github&utm_medium=referral&utm_campaign=readme_zh) · [渠道状态](docs/PUBLIC_DOWNLOADS.zh-CN.md) · [软件源与签名](docs/FEATHER_SOURCE.md)
- **故障排查** — [常见问题](docs/USER_GUIDE.zh-CN.md#20-常见问题与排查顺序) · [支持说明](SUPPORT.md)
- **参与开发** — [工程指南](FloeAgent/README.md) · [架构](docs/ARCHITECTURE_OVERVIEW.md) · [文档中心](docs/README.md)

<details>
<summary>Mac 旧版迁移与 iPhone / iPad 设备自动化</summary>

**旧版 Floe Bridge。** Mac 统一版已内置可选的 Bridge，日常工作无需另装。只有在同一台 Apple 芯片 Mac 上运行 iPad 版、需要访问这台 Mac 的终端与文件时，才涉及旧版的本机通道。实体 iPhone 和 iPad 不使用这个通道。迁移前保存工作，退出旧程序，避免同时运行。查看[旧版迁移帮助](https://www.floe-agent.com/docs/zh.html#mac-bridge)。

**Floe iOS Bridge** 是独立的设备自动化应用，当前版本尚未接入 Floe 主应用。首次设置需要电脑、支持网络扩展的开发签名和开发者配对。详见[安装指南](FloeIOSBridge/INSTALL.zh-CN.md)。

</details>

## 模型、权限与隐私

云端 AI 使用你自行配置的服务商与 API Key（**BYOK：自备密钥**）。支持的 iOS/iPadOS 设备还可使用 Apple 系统模型或 Beta 阶段的下载式本地模型；Android 当前使用云端服务。本地选项以设备内存、模型准备状态和所选版本为准。

云端模型请求直接发送到你配置的服务商；支持的本地模型在设备上完成推理。Floe 作者不提供模型 API、模型托管或 API 额度。密钥使用设备受保护的存储，上传与远程操作遵循你授予的权限。请在使用前检查 AI 生成的内容。

[免责声明与使用说明](docs/DISCLAIMER.zh-CN.md) · [安全策略](SECURITY.md)

## 从源码构建

**源码与发行版。** 主分支包含正在开发的[主题与节日动效](docs/holidays/THEMES.zh-CN.md)和[下一版桌面工作流](docs/DESKTOP_WORKFLOW.zh-CN.md)。安装前请按上方[公开版本](#开始使用)核对可用功能。

iOS/iPadOS 开发需要 macOS、完整 Xcode 与 XcodeGen。SDK、依赖和签名要求以工程指南为准；iOS/iPadOS 26 仍是兼容目标。

```bash
git clone https://github.com/JiangNanGenius/floe-agent.git
cd floe-agent/FloeAgent
bash scripts/gen_project.sh
open FloeAgent.xcodeproj
```

[iOS 构建指南](FloeAgent/README.md) · [Android Full APK 构建指南](FloeAndroid/README.md) · [Mac Bridge 构建指南](docs/FLOE_MAC_BRIDGE.md#building-and-distributing) · [iOS Bridge 构建指南](FloeIOSBridge/README.md#build-and-sign)

Gitee 同步源码与发布记录，详见[镜像说明](docs/FLOE_GITEE_RELEASE_MIRROR.md)。

## 贡献与许可证

**[GitHub Issues](https://github.com/JiangNanGenius/floe-agent/issues) 是功能建议与故障报告的主要渠道。** 请附上版本、设备和复现步骤。App 内日志用于补充诊断资料，按维护精力处理。

参与开发前请阅读 [CONTRIBUTING.md](CONTRIBUTING.md)，安全漏洞请通过 [SECURITY.md](SECURITY.md) 私下报告。

Floe 原创代码采用 [MPL 2.0](LICENSE)。第三方组件保留各自许可证与声明，可在 App 的“设置 → 诊断与关于 → 第三方许可”中查看。
