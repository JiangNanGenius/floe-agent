<!-- docs-updated: 2026-12-24 -->
# Windows 11 x64 Public Preview

[简体中文](WINDOWS_GUIDE.zh-CN.md) · [Preview 1 downloads and notes](https://github.com/JiangNanGenius/floe-agent/releases/tag/floe-windows-v1.0.0-preview.1) · [Other platforms](PUBLIC_DOWNLOADS.md)

## 1. Check the installer

1. Download `Floe-Agent-Setup-1.0.0-preview.1-x64.exe` and its matching `.exe.sha256` file. The ZIP is for the updater.
2. Open PowerShell in the download folder. Calculate the installer hash, then display the published checksum.

```powershell
Get-FileHash .\Floe-Agent-Setup-1.0.0-preview.1-x64.exe -Algorithm SHA256
Get-Content .\Floe-Agent-Setup-1.0.0-preview.1-x64.exe.sha256
```

3. Compare all 64 hexadecimal digits, ignoring case. If they differ, stop and download again from the release page. Setup has no Authenticode signature and Windows may show an unknown publisher. A matching hash checks file contents only. Stop if you cannot verify the source.
4. Install for the current user. Check for updates in Settings and confirm installation. Uninstalling retains conversations and settings.

## 2. Try one file

1. In Settings, choose the interface your provider supports. Enter the endpoint, model ID and your own key. Preview 1 supports OpenAI Chat Completions, Responses and Anthropic Messages. Send a short question in Chat and check for a reply.
2. Put a non-sensitive `brief.txt` in an empty folder and attach that folder as a project. In Plan, ask “Read only brief.txt and list three questions to verify.” Check each against the original.
3. Switch to Execute and ask “Write the questions to a new review.md. Preserve the original.” Check the command, directory and destination before approval. Open the new file in Explorer and check that the original is unchanged.
4. For request errors, check the API type, endpoint and model ID. If chat works but writing fails, check the selected mode and project folder. For WSL, [check your distribution](LINUX_GUIDE.md).

<a id="3-follow-an-existing-task-from-your-phone"></a>
<a id="device-link"></a>

## 3. Device connections (Beta) · Follow a task from your phone

Device connections start off. Create the task on Windows, enable device connections, pair a trusted mobile device and grant access. Confirm the host and task before checking progress, answering, approving, steering or stopping it. If missing, check the connection and permissions on the computer. Execution stays on Windows. Check the files in the original project.
