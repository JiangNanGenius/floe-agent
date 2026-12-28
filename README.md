<p align="center"><strong>Floe Agent · Use your own model to create files you can open and edit.</strong></p>

**Build an interactive checklist on iPad.** Turn a workshop schedule and supply list into an offline web page. Check off paper and brushes, watch the count reach 2, then ask Floe to add a reset button to the same page.

[Try it step by step](#see-floe-at-work) · [Choose a download](#get-started) · [Get started on Mac](docs/MAC_GUIDE.md) · [Install on Windows](docs/WINDOWS_GUIDE.md) · [Install on Linux](docs/LINUX_GUIDE.md)

<p align="center">
  <a href="https://www.floe-agent.com/en/features?utm_source=github&amp;utm_medium=referral&amp;utm_campaign=readme_demo_en#film"><img src="docs/images/showcase/floe-en.jpg" width="100%" alt="Floe Agent · Your models. Your files. Your machines. The Workshop Brief PDF open in Notes on iPad"></a>
</p>
<p align="center"><a href="README.zh-CN.md">Simplified Chinese</a> · <a href="https://www.floe-agent.com/en?utm_source=github&amp;utm_medium=referral&amp;utm_campaign=readme_en">floe-agent.com</a> · <a href="https://www.floe-agent.com/en/releases?utm_source=github&amp;utm_medium=referral&amp;utm_campaign=readme_en">Releases &amp; updates</a> · <a href="docs/README.md">Documentation</a></p>

<p align="center">
  <a href="https://apps.apple.com/app/id6801209053"><img src="docs/images/install/app-store.svg" alt="Download Floe Agent on the App Store" width="144" height="56"></a>
  <a href="https://altdirect.app/?url=https%3A%2F%2Fraw.githubusercontent.com%2FJiangNanGenius%2Ffloe-agent%2Fmain%2Ffeather.json"><img src="docs/images/install/self-signing.svg" alt="Self-signing stores: Feather and AltStore" width="144" height="56"></a>
  <a href="https://discord.gg/qRJJAV8hzT"><img src="docs/images/install/discord-en.png" alt="Join the Floe Discord community" width="144" height="56"></a>
</p>

[Install](#get-started) · [Features](#features) · [Guides](#documentation) · [Build](#build-from-source) · [Feedback](#contributing-and-license)

## See Floe at work

Floe is an open-source AI workspace. [Connect a model that supports tools](docs/SHARED_GUIDE.md), start a task on iPad and choose an empty project. You can do this exercise without installing Linux.

1. **Create the page.** Ask “Save an offline page as `index.html` in the current folder for our Saturday workshop at 10 am. Add checkboxes for paper, brushes and a water bottle. Show the number of items packed at the top. Keep everything in this one file.”
2. **Check the result.** Open `index.html` from the task files and switch to preview. Check two items. The count should be 2. If you only get a code block, check that the current mode allows file edits and ask Floe to save the page in the project.
3. **Edit the same file.** Ask “Add a reset button to the existing page and keep all three items.” Reopen the preview, check two items and press Reset. All three boxes should be clear and the count should return to 0.

**Pick up where you left off.** In the [iOS / iPadOS 1.9.23 build for self-signing on GitHub](https://github.com/JiangNanGenius/floe-agent/releases/tag/v1.9.23), find the conversation by file type in Task Center → File Tasks. To plan the launch, enable Proactive Assistant (Beta) in Settings and follow the project’s `Notes.md`. Add `- [ ] Plan the workshop website launch`. Review the steps and acceptance checks in Activity. Choose **New task from plan**, check the project and request, then send.

**Save a result on Android.** In 1.0.38, choose **Add to current project** on a result card and pick a folder and filename. The original stays in place.

[**Explore the workshop demo**](https://www.floe-agent.com/en/features?utm_source=github&utm_medium=referral&utm_campaign=readme_demo_en#film) · [Earlier film on YouTube · Chinese interface](https://www.youtube.com/watch?v=nwesxhIiXuw) · [Bilibili (in Chinese)](https://www.bilibili.com/video/BV1mA4x6nETP/) · [Explore the interactive feature tour](https://www.floe-agent.com/en/features?utm_source=github&utm_medium=referral&utm_campaign=readme_en)

Recorded on iOS/iPadOS. Android's workflows and limits are described in its [own guide](docs/ANDROID_GUIDE.md).

## Get started

**Work directly on your computer.** Install Floe Agent for Mac, Windows 11 x64 or Linux desktop (x86_64). Connect a model and open a project to chat, edit files and run commands.

Choose a build for your device in the [release centre](https://www.floe-agent.com/en/releases?utm_source=github&utm_medium=referral&utm_campaign=readme_en).

| Product | Install or explore | What to know |
| --- | --- | --- |
| **Floe Agent · iOS / iPadOS** | [App Store](https://apps.apple.com/app/id6801209053) · [GitHub IPA 1.9.23 (451)](https://github.com/JiangNanGenius/floe-agent/releases/tag/v1.9.23) | iOS / iPadOS 26+. Store versions vary by region. The GitHub build requires self-signing and may include newer features. |
| **Floe Agent · Android** | [1.0.38 (147) Full APK](https://github.com/JiangNanGenius/floe-agent/releases/tag/android/v1.0.38) · [Setup](docs/ANDROID_GUIDE.md) | Android 9+ ARM64. For a first install or an upgrade from build 145, choose the file ending in `full-arm64-v8a.apk`. |
| **Floe Agent · Mac** | [1.11.42 (72) DMG](https://github.com/JiangNanGenius/floe-agent/releases/tag/floe-mac-v1.11.42) · [Guide](docs/MAC_GUIDE.md) | Apple silicon, macOS 15+. Run commands locally in your project. |
| **Windows 11 x64** | [1.0.2 release](https://github.com/JiangNanGenius/floe-agent/releases/tag/floe-windows-v1.0.2) · [Installation](docs/WINDOWS_GUIDE.md) | In-app updates require your confirmation. For manual installation, verify the source and SHA-256 of the Setup EXE. It has no Authenticode signature. |
| **Linux x86_64** | [1.1.4 Desktop and CLI](https://github.com/JiangNanGenius/floe-agent/releases/tag/floe-linux-v1.1.4) · [Downloads and checksums](docs/LINUX_GUIDE.md) | Choose Desktop for device workflows. Upgrade manually. SHA-256 checksums are available without a separate signature. |

**Follow desktop tasks from your phone (Beta).** Start a task on [Mac](docs/MAC_GUIDE.md#device-sync) or [Windows](docs/WINDOWS_GUIDE.md#device-link), then pair and authorize your phone to check progress and answer questions. Commands still run on the computer. This connection is separate from iCloud sync.

[Compare features and updates by channel](docs/PUBLIC_DOWNLOADS.md).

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
- **Voice & meetings** — Dictate drafts, hold voice conversations, record meetings, transcribe and organize notes with your selected services. [Voice](docs/USER_GUIDE.md#16-voice-input-and-transcription) · [Meeting workflows](docs/IOS_RECIPES.md#from-meeting-audio-to-a-reminder)
- **Skills & automation** — Discover reviewed skills, manage their dependencies and versions, and connect configured MCP and automation services. [Skill Hub on the web](https://www.floe-agent.com/en/skills?utm_source=github&utm_medium=referral&utm_campaign=readme_en) · [Skills & MCP](docs/USER_GUIDE.md#17-skills-mcp-mail-and-automation)

[Space and specialist workbenches](docs/WORKSPACES_GUIDE.md) add workflows for diagrams, music, LaTeX, GIS, electronics, manufacturing and print preparation, depending on the chosen build. **Features vary by platform and release.** The Android guide covers its phone control, self-ADB, project Linux and external-editor workflows; Android CAD/3D preview is separate from the iOS modeling editor.

## Documentation

Start with your platform; use the shared guide for models, tasks and files.

- **First result** — [Quickstart](docs/QUICKSTART.md) · [Quickstart in Chinese](docs/QUICKSTART.zh-CN.md)
- **iOS / iPadOS** — [Website guide index](https://www.floe-agent.com/docs/ios/en.html?utm_source=github&utm_medium=referral&utm_campaign=ios_docs_readme_en) · [Full manual](docs/USER_GUIDE.md) · [Workspace tutorials](docs/WORKSPACES_GUIDE.md)
- **Windows 11 x64** — [Installation, upgrades and file tasks](docs/WINDOWS_GUIDE.md)
- **Linux** — [Desktop, CLI, mobile runtimes and Windows WSL](docs/LINUX_GUIDE.md)
- **Android** — [Website guide index](https://www.floe-agent.com/docs/android/en.html?utm_source=github&utm_medium=referral&utm_campaign=android_guide_readme_en) · [Android manual](docs/ANDROID_GUIDE.md) · [Android 9/10 USB activation](docs/ANDROID_GUIDE.md#32-android-910-one-time-usb-setup-from-a-computer)
- **Shared workflows** — [Models, tasks & files](docs/SHARED_GUIDE.md)
- **Mac** — [Install Floe, open a project and resume a task](docs/MAC_GUIDE.md)
- **Versions & installation** — [Release centre](https://www.floe-agent.com/en/releases?utm_source=github&utm_medium=referral&utm_campaign=readme_en) · [Channel status](docs/PUBLIC_DOWNLOADS.md) · [Signing & sources](docs/FEATHER_SOURCE.md)
- **Troubleshooting** — [Common issues](docs/USER_GUIDE.md#20-troubleshooting) · [Support](SUPPORT.md)
- **Development** — [Engineering guide](FloeAgent/README.md) · [Architecture](docs/ARCHITECTURE_OVERVIEW.md) · [Documentation hub](docs/README.md)

<details>
<summary>Mac migration and iPhone or iPad automation</summary>

**Legacy Floe Bridge.** Floe Agent for Mac includes optional Bridge controls. No separate installation is needed for everyday work. The legacy local connection lets the iPad app running on the same Apple silicon Mac use that Mac’s terminal and files. Physical iPhones and iPads do not use this connection. Save your work and quit the old app before opening the new one. See the [Mac migration guide](https://www.floe-agent.com/docs/en.html#mac-bridge).

**Floe iOS Bridge** is a separate device automation app. It does not yet connect to the main Floe app. Setup requires a computer, a development signature with the Network Extension entitlement and developer pairing. See the [installation guide](FloeIOSBridge/INSTALL.md).

</details>

## Models, permissions and privacy

For AI, connect your own cloud provider using an API key (**BYOK: bring your own key**). Supported iOS/iPadOS devices can also use Apple's system model or downloaded local models in Beta. Android currently uses cloud providers. Device memory, model readiness and the selected release determine which local options are available.

Cloud model requests go directly to the provider you configure; supported local models perform inference on your device. Floe's maintainer does not provide a model API, model hosting or API credits. Credentials use protected device storage; uploads and remote actions follow the permissions you grant. Review AI-generated content before using it.

[Disclaimer and usage terms](docs/DISCLAIMER.md) · [Security policy](SECURITY.md)

## Build from source

**Source and releases.** The main branch includes work in progress on [themes and seasonal effects](docs/holidays/THEMES.md) and [upcoming desktop workflows](docs/DESKTOP_WORKFLOW.md). Check the [published builds](#get-started) for features available on your device.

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
