<p align="center">
  <a href="https://www.floe-agent.com/en/features?utm_source=github&amp;utm_medium=referral&amp;utm_campaign=readme_demo_en#film"><img src="docs/images/showcase/floe-en.jpg" width="100%" alt="Floe Agent · Your models. Your files. Your machines. A stargazing website built on iPad"></a>
</p>

<p align="center"><strong>An open-source AI workspace for code, documents and design. Bring your own model.</strong></p>
<p align="center"><a href="README.zh-CN.md">简体中文</a> · <a href="https://www.floe-agent.com/en?utm_source=github&amp;utm_medium=referral&amp;utm_campaign=readme_en">floe-agent.com</a> · <a href="https://www.floe-agent.com/en/releases?utm_source=github&amp;utm_medium=referral&amp;utm_campaign=readme_en">Releases &amp; updates</a> · <a href="docs/README.md">Documentation</a></p>

<p align="center">
  <a href="https://apps.apple.com/app/id6801209053"><img src="docs/images/install/app-store.svg" alt="Download Floe Agent on the App Store" width="144" height="56"></a>
  <a href="https://www.floe-agent.com/en?utm_source=github&amp;utm_medium=referral&amp;utm_campaign=beta_readme_en#beta"><img src="docs/images/install/testflight.svg" alt="Apply for TestFlight on the website" width="144" height="56"></a>
  <a href="https://altdirect.app/?url=https%3A%2F%2Fraw.githubusercontent.com%2FJiangNanGenius%2Ffloe-agent%2Fmain%2Ffeather.json"><img src="docs/images/install/self-signing.svg" alt="Self-signing stores: Feather and AltStore" width="144" height="56"></a>
  <a href="https://discord.gg/qRJJAV8hzT"><img src="docs/images/install/discord-en.png" alt="Join the Floe Discord community" width="144" height="56"></a>
</p>

[Install](#get-started) · [Features](#features) · [Guides](#documentation) · [Build](#build-from-source) · [Feedback](#contributing-and-license)

## See Floe at work

Try asking Floe on iPad to “build a weekend stargazing website with a packing checklist.” Preview the page, edit a line of HTML and refresh to see the change.

[**Watch the demo · 0:45**](https://www.floe-agent.com/en/features?utm_source=github&utm_medium=referral&utm_campaign=readme_demo_en#film) · [Watch on YouTube](https://www.youtube.com/watch?v=nwesxhIiXuw) · [Bilibili 中文版](https://www.bilibili.com/video/BV1mA4x6nETP/) · [Explore the interactive feature tour](https://www.floe-agent.com/en/features?utm_source=github&utm_medium=referral&utm_campaign=readme_en)

Recorded on iOS/iPadOS. Android's workflows and limits are described in its [own guide](docs/ANDROID_GUIDE.md).

## Get started

Choose a build for your device in the [release centre](https://www.floe-agent.com/en/releases?utm_source=github&utm_medium=referral&utm_campaign=readme_en).

| Product | Install or explore | What to know |
| --- | --- | --- |
| **Floe Agent · iOS / iPadOS** | [App Store](https://apps.apple.com/app/id6801209053) · [Apply for TestFlight](https://www.floe-agent.com/en?utm_source=github&utm_medium=referral&utm_campaign=beta_readme_en#beta) · [GitHub IPA releases](https://www.floe-agent.com/en/releases?platform=ios&utm_source=github&utm_medium=referral&utm_campaign=readme_en) | iOS/iPadOS 26+. App Store availability follows your storefront; TestFlight availability follows your test group. GitHub IPAs require your own signing. |
| **Floe Agent · Android** | [Download the Full APK](https://www.floe-agent.com/en/releases?platform=android&utm_source=github&utm_medium=referral&utm_campaign=readme_en) · [Setup guide](docs/ANDROID_GUIDE.md) | Android 9+ ARM64, independently distributed. Check the selected release's prerelease status and installation requirements. |
| **Floe Agent · Mac** | [Download for Mac](https://github.com/JiangNanGenius/floe-agent/releases/tag/floe-mac-v1.11.38) | Apple silicon, macOS 15+. Existing Floe Bridge users can choose **Check for Updates**. |

App Store, TestFlight and GitHub releases update independently. Use the selected release notes and [dated channel status](docs/CURRENT_STATUS.md) to choose a build; publication on GitHub does not establish availability in an Apple channel.

<details>
<summary>Companion apps · Floe Bridge and Floe iOS Bridge</summary>

| Product | Install or explore | What to know |
| --- | --- | --- |
| **Floe Bridge · Mac** | [Companion overview](https://www.floe-agent.com/en/bridge?utm_source=github&utm_medium=referral&utm_campaign=readme_en) · [Downloads](https://www.floe-agent.com/en/releases?platform=bridge&utm_source=github&utm_medium=referral&utm_campaign=readme_en) | Optional menu-bar companion for Floe running on the **same Mac**: terminal, files and MCP. |
| **Floe iOS Bridge** | [Companion overview](https://www.floe-agent.com/en/ios-bridge?utm_source=github&utm_medium=referral&utm_campaign=readme_en) · [Install guide](FloeIOSBridge/INSTALL.md) · [Downloads](https://www.floe-agent.com/en/releases?platform=ios-bridge&utm_source=github&utm_medium=referral&utm_campaign=readme_en) | Separate iPhone/iPad device-control app. Initial setup needs a computer, signing and developer pairing; main Floe integration is outside its current release. |

</details>

<details>
<summary>Self-signing stores: setup and source URL</summary>

Use the Self-signing button above, choose Feather or AltStore on the shared page, then follow your signing method.

Or copy the source URL manually:

```text
https://raw.githubusercontent.com/JiangNanGenius/floe-agent/main/feather.json
```

[Source and signing guide](docs/FEATHER_SOURCE.md)

</details>

**First task** · [Connect a model](docs/SHARED_GUIDE.md), start a task and select an empty folder. Try “Make a checklist for a Friday draft and a Monday review. Save it as plan.md.” Open the file, check both dates and ask Floe to add an owner column. Basic file editing works without a model.

| What do you want to do? | Start here |
| --- | --- |
| Make a site on iPad or plan a route on iPhone | [First web page](docs/IOS_RECIPES.md) · [Maps and stops](docs/IOS_RECIPES.md#maps-and-multiple-stops) |
| Upgrade on Mac or find a file from a phrase | [Mac guide](docs/MAC_GUIDE.md) · [Resume interrupted work](docs/MAC_GUIDE.md#resume-interrupted-work) |
| Set up tools or reconnect on Android | [Install and update](docs/ANDROID_GUIDE.md) · [Check a task environment](docs/ANDROID_GUIDE.md#check-a-task-environment) |

iOS and iPadOS share an on-device Linux runtime across tasks. Android manages Linux by project. Mac runs commands natively. Check the project and target directory before approving a command.

### [Five advanced workshops · Plan an event](docs/WORKSHOP.md)

[Download the workshop files](https://www.floe-agent.com/docs/workshop.zip). Revise a sign, check a 24-person budget, edit a 12-second clip and find two errors in a draft review.

[Parametric CAD](docs/CAD_WORKSHOP.md) · [Office delivery](docs/OFFICE_WORKSHOP.md) · [Video editing](docs/MEDIA_WORKSHOP.md) · [Remote development](docs/REMOTE_WORKSHOP.md) · [Multi-agent review](docs/AGENT_WORKSHOP.md)

### Follow the data

[Download the exercise](https://www.floe-agent.com/docs/field-report.zip) and use one dataset throughout.

- [Map analysis and reports](docs/FIELD_REPORT.md) · Query sites, aggregate by district, export GeoJSON, cross-check with Python and typeset a PDF.
- [Scheduling and MCP](docs/AUTOMATION_LAB.md) · Remove a row to test failure handling, then connect Shortcuts and a custom tool.
- [Meetings to reminders](docs/IOS_RECIPES.md#from-meeting-audio-to-a-reminder) · [Schematic and PCB updates](docs/IOS_RECIPES.md#update-a-schematic-and-pcb-in-both-directions) · [Mac source search](docs/MAC_GUIDE.md#find-the-right-version-across-two-projects) · [Android file conflicts](docs/ANDROID_GUIDE.md#73-reconcile-edits-made-in-two-apps)

## Features

### Write code and preview it on your device

Inspect tool calls, open generated files and review Git changes in the same task. Run shell commands, Python, Node.js and local web servers in an on-device Linux environment. Download the environment separately and choose compatible packages.

<p align="center">
  <img src="docs/images/showcase/code-en.jpg" width="49%" alt="Editing source files">
  <img src="docs/images/showcase/preview-en.jpg" width="49%" alt="Previewing a local web page">
</p>

[Tasks](docs/USER_GUIDE.md#3-tasks-and-workspace-ownership) · [Linux & development](docs/USER_GUIDE.md#9-local-terminal-and-linux-performance)

### Read in Notes, edit in Office

Mark up PDFs with Apple Pencil and ask the document assistant about a selection. Open DOCX, XLSX and PPTX files in the workspace to keep editing.

<p align="center">
  <img src="docs/images/showcase/notes-en.jpg" width="49%" alt="Reading a PDF in Notes">
  <img src="docs/images/showcase/office-sheet-en.jpg" width="49%" alt="Editing a budget spreadsheet">
</p>

[Notes](docs/USER_GUIDE.md#7-notes-import-search-and-handwriting) · [Office](docs/USER_GUIDE.md#8-office-edit-annotate-save-and-reopen)

### More workspaces and tools

- **Drawings & 3D** — On iOS/iPadOS, edit 2D drawings and native 3D models, continue with the work assistant, and present or export the result. [2D drawings](docs/USER_GUIDE.md#14-engineering-drawings-and-ai-review) · [3D workbench](docs/USER_GUIDE.md#3d-models-one-unified-workbench)
- **Canvas & media** — Organize material on a canvas and work on image, video and audio projects in dedicated editors. [Canvas & media](docs/USER_GUIDE.md#15-canvas-images-audio-and-video)
- **Voice & meetings** — Dictate drafts, hold voice conversations, record meetings, transcribe and organize notes with your selected services. [Voice](docs/USER_GUIDE.md#16-voice-input-and-transcription) · [Meeting workflows](docs/WORKSPACES_GUIDE.md#2-meetings-record-transcribe-minutes--185)
- **Skills & automation** — Discover reviewed skills, manage their dependencies and versions, and connect configured MCP and automation services. [Skill Hub on the web](https://www.floe-agent.com/en/skills?utm_source=github&utm_medium=referral&utm_campaign=readme_en) · [Skills & MCP](docs/USER_GUIDE.md#17-skills-mcp-mail-and-automation)

[Space and specialist workbenches](docs/WORKSPACES_GUIDE.md) add workflows for diagrams, music, LaTeX, GIS, electronics, manufacturing and print preparation, depending on the chosen build. **Features vary by platform and release.** The Android guide covers its phone control, self-ADB, project Linux and external-editor workflows; Android CAD/3D preview is separate from the iOS modeling editor.

## Documentation

Start with your platform; use the shared guide for models, tasks and files.

- **First result** — [Quickstart](docs/QUICKSTART.md) · [中文快速开始](docs/QUICKSTART.zh-CN.md)
- **iOS / iPadOS** — [Website guide index](https://www.floe-agent.com/docs/ios/en.html?utm_source=github&utm_medium=referral&utm_campaign=ios_docs_readme_en) · [Full manual](docs/USER_GUIDE.md) · [Workspace tutorials](docs/WORKSPACES_GUIDE.md)
- **Android** — [Website guide index](https://www.floe-agent.com/docs/android/en.html?utm_source=github&utm_medium=referral&utm_campaign=android_guide_readme_en) · [Android manual](docs/ANDROID_GUIDE.md) · [Android 9/10 USB activation](docs/ANDROID_GUIDE.md#32-android-910-one-time-usb-setup-from-a-computer)
- **Shared workflows** — [Models, tasks & files](docs/SHARED_GUIDE.md)
- **Bridge companions** — [Mac Bridge](docs/USER_GUIDE.md#mac-bridge-quickstart) · [iOS Bridge](FloeIOSBridge/INSTALL.md)
- **Versions & installation** — [Release centre](https://www.floe-agent.com/en/releases?utm_source=github&utm_medium=referral&utm_campaign=readme_en) · [Channel status](docs/CURRENT_STATUS.md) · [Signing & sources](docs/FEATHER_SOURCE.md)
- **Troubleshooting** — [Common issues](docs/USER_GUIDE.md#20-troubleshooting) · [Support](SUPPORT.md)
- **Development** — [Engineering guide](FloeAgent/README.md) · [Architecture](docs/ARCHITECTURE_OVERVIEW.md) · [Documentation hub](docs/README.md)

## Models, permissions and privacy

For AI, connect your own cloud provider using an API key (**BYOK: bring your own key**). Supported iOS/iPadOS devices can also use Apple's system model or downloaded local models in Beta. Android currently uses cloud providers. Device memory, model readiness and the selected release determine which local options are available.

Cloud model requests go directly to the provider you configure; supported local models perform inference on your device. Floe's maintainer does not provide a model API, model hosting or API credits. Credentials use protected device storage; uploads and remote actions follow the permissions you grant. Review AI-generated content before using it.

[Disclaimer and usage terms](docs/DISCLAIMER.md) · [Security policy](SECURITY.md)

## Build from source

For iOS/iPadOS, use macOS, a full Xcode installation and XcodeGen. See the engineering guide for current SDK, dependency and signing requirements; iOS/iPadOS 26 remains a compatibility target.

```bash
git clone https://github.com/JiangNanGenius/floe-agent.git
cd floe-agent/FloeAgent
bash scripts/gen_project.sh
open FloeAgent.xcodeproj
```

[iOS build guide](FloeAgent/README.md) · [Android Full APK build guide](FloeAndroid/README.md) · [Mac Bridge build guide](docs/FLOE_MAC_BRIDGE.md#building-and-distributing) · [iOS Bridge build guide](FloeIOSBridge/README.md#build-and-sign)

Gitee synchronizes source and release records. See the [mirror guide](docs/FLOE_GITEE_RELEASE_MIRROR.md).

## Contributing and license

**[GitHub Issues](https://github.com/JiangNanGenius/floe-agent/issues) is the main channel for feature requests and bug reports.** Include your version, device and reproduction steps. In-app logs provide optional diagnostic material and are handled as time permits.

Read [CONTRIBUTING.md](CONTRIBUTING.md) before contributing. Report vulnerabilities privately through [SECURITY.md](SECURITY.md).

Original Floe code is licensed under [MPL 2.0](LICENSE). Third-party components retain their own licenses and notices, available in the app under Settings → Diagnostics & About → Third-Party Licenses.
