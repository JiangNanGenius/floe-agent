# Floe Agent 1.11.32 for Mac

适用于 Apple 芯片和 macOS 15 或更新版本。可从 Floe Agent 或 Floe Bridge 检查更新。

- 减少粘贴大段中文、继续输入和切换长会话时的重复刷新。普通输入框和展开编辑器使用同一份草稿。
- 超过 1 MiB 的草稿仍可作为正文保存。所有草稿共用 32 MiB 的本地存储上限。容量不足时，受影响的草稿会显示提示，其最新修改保留在内存中，释放空间后自动重试。其他草稿仍可保存。
- 更新安装前等待草稿保存完成。退出应用或切回 Bridge 时会检查写入结果。
- 对齐共享会话数据库到版本 70。升级后请继续使用本版或更新版本，旧客户端不能打开升级后的数据库。

## English

For Apple silicon Macs running macOS 15 or later. Use Check for Updates in Floe Agent or Floe Bridge.

- Reduced workbench refreshes when pasting and editing large drafts. The inline and expanded editors share one draft.
- Drafts larger than 1 MiB stay editable as text. All drafts share a 32 MiB local archive. If a change does not fit, the affected draft shows a warning and keeps the edit in memory. Saving retries when space becomes available. Other drafts can still save.
- Updates wait for draft saves. Quitting and switching to Bridge check that writes succeeded.
- The shared conversation database upgrades to schema 70. Use this release or a newer version after upgrading. Older clients cannot open the upgraded database.
