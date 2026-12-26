# Floe Agent for Windows 1.0.0 · Build 9

Windows 11 x64

## 中文

- 在任务侧栏阅读网页时，如果服务器只返回部分内容，即使这段内容很短，也会看到提示。
- 临时聊天会明确提示网页内容是否只收到一部分，或是否只保留了开头。不会自动重新抓取网页。

从 Preview 8 手动升级时，请先从系统托盘退出 Floe Agent，再运行同一用户的安装程序，无需卸载旧版。请核对安装包及同名 .sha256 文件。安装包未使用 Authenticode 签名，Windows 可能提示未知发布者。自动更新需要另行启用。

## English

- The task sidebar flags partial web responses, even when the returned text is short.
- Temporary chat distinguishes a partial server response from a shortened preview. It does not automatically fetch the page again.

To upgrade manually from Preview 8, quit Floe Agent from the system tray and run the installer under the same Windows account. Keep the existing installation in place. Check the installer against its .sha256 file. The installer has no Authenticode signature, so Windows may show an unknown publisher warning. Automatic discovery requires separate activation.
