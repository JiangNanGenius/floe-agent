<!-- docs-updated: 2027-01-02 -->
# Windows 11 x64

<a id="windows-11-x64-public-preview"></a>

[简体中文](WINDOWS_GUIDE.zh-CN.md) · [1.0.4 downloads and notes](https://github.com/JiangNanGenius/floe-agent/releases/tag/floe-windows-v1.0.4) · [Other platforms](PUBLIC_DOWNLOADS.md)

## 1. Check the installer

1. If you already have Floe, check for updates in Settings and confirm installation when prompted. For a manual install, download [Floe-Agent-Setup-1.0.4-x64.exe](https://github.com/JiangNanGenius/floe-agent/releases/download/floe-windows-v1.0.4/Floe-Agent-Setup-1.0.4-x64.exe) and its [checksum file](https://github.com/JiangNanGenius/floe-agent/releases/download/floe-windows-v1.0.4/Floe-Agent-Setup-1.0.4-x64.exe.sha256). The ZIP is for the updater.
2. Open PowerShell in the download folder. Calculate the installer hash, then display the published checksum.

```powershell
Get-FileHash .\Floe-Agent-Setup-1.0.4-x64.exe -Algorithm SHA256
Get-Content .\Floe-Agent-Setup-1.0.4-x64.exe.sha256
```

3. Compare all 64 hexadecimal digits, ignoring case. If they differ, stop and download again from the release page. Setup has no Authenticode signature and Windows may show an unknown publisher. A matching hash checks file contents only. Stop if you cannot verify the source.
4. Before a manual upgrade, save your work, quit Floe Agent from the system tray and run Setup under the same Windows account. For a first install, use your current account. Uninstalling retains conversations and settings.

Choose an empty folder on a local disk in Setup. When changing locations, leave the old copy in place until Setup verifies the new installation.

**The work folder can live on a different drive.** Open Settings → Data and storage → Change work folder and select a parent folder. Floe creates `Floe Data` and moves the database, saved attachments, tasks and caches on the next full restart. Keep both drives connected with enough room for both copies. Existing project folders stay in place. Common package managers launched by Floe default to the new cache location. Project-local dependencies, WSL and tools with explicit paths keep their own locations.

## 2. Try one file

1. Open Settings → Model providers. Select OpenAI Chat Completions, Responses or Anthropic Messages. Enter the endpoint and the provider’s key if required. If Fetch models is unavailable, enter the model ID manually. Test model call sends a short message and may incur charges. Save your settings and try a regular task too. For an HTTP service, Windows accepts only loopback addresses.
2. Put a non-sensitive `brief.txt` in an empty folder and attach that folder as a project. In Plan, ask “Read only brief.txt and list three questions to verify.” Check each against the original.
3. Switch to Execute and ask “Write the questions to a new review.md. Preserve the original.” Check the command, directory and destination before approval. Open the new file in Explorer and check that the original is unchanged.
4. For request errors, check the API type, endpoint and model ID. If chat works but writing fails, check the selected mode and project folder. For WSL, [check your distribution](LINUX_GUIDE.md).

### Models and approvals

In Model providers, fetch the list, search and select several models, then save once. Presets and online results are labeled separately. A failed refresh keeps the previous selection. Edit a saved model to set context, maximum output and reasoning effort. Leave maximum output blank for the provider default. Turn on Omit reasoning parameters for incompatible services. Agent and Plan share the model preference. Chat has its own choice. Hidden models can review actions. Disabling a model removes its reviewer assignment.

Choose the default for new tasks under Approvals and permissions. Auto approval covers only eligible text edits in authorized projects. Routine changes can proceed directly. Eligible repository edits go to your chosen reviewer, which may receive your instructions, relative paths and proposed changes. Missing reviewers, failed reviews and higher risk require confirmation. Full access requires a second confirmation and supports an optional app password. Commands and remote or web writes still require confirmation. Choose the policy again after moving a task to another project.

<a id="3-follow-an-existing-task-from-your-phone"></a>
<a id="device-link"></a>

## 3. Device connections (Beta) · Follow a task from your phone

Device connections start off. Create the task on Windows, enable device connections, pair a trusted mobile device and grant access. Confirm the host and task before checking progress, answering, approving, steering or stopping it. If missing, check the connection and permissions on the computer. Execution stays on Windows. Check the files in the original project.
