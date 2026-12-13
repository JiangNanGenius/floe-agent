# Floe Agent 1.11.33 for Mac

适用于 Apple 芯片和 macOS 15 或更新版本。可从 Floe Agent 或 Floe Bridge 检查更新。

- 切换会话时并行读取历史、计划和目标，减少侧边栏和菜单的重复刷新。快速改选时，过期的读取结果会被丢弃。
- 长回复生成时局部更新正文和思考区。相邻短段落合并排版，链接和代码块保留独立操作。
- 工具记录在后台解析。重开会话时，先恢复待回答的问题，再读取消息队列，避免漏掉新加入的引导消息。

沿用 1.11.32 的会话数据库版本 70。从更早的版本升级后，请继续使用 1.11.32 或更新版本。

## English

For Apple silicon Macs running macOS 15 or later. Use Check for Updates in Floe Agent or Floe Bridge.

- Switching conversations loads history, plans and goals in parallel and reduces sidebar and menu refreshes. Outdated reads are discarded when the selection changes.
- Streaming replies update the live answer and reasoning rows. Short paragraphs share text layout while links and code blocks retain their controls.
- Tool records are decoded in the background. Reopening a conversation restores pending questions before reading the queue so newly enqueued guidance appears.

The conversation database remains at schema 70, introduced in 1.11.32. After upgrading from an earlier version, use 1.11.32 or later.
