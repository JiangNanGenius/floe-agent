<!-- docs-updated: 2026-12-14 -->
# Using Floe Agent on Mac

[简体中文](MAC_GUIDE.zh-CN.md) · [Models and files](SHARED_GUIDE.md) · [Mac 1.11.35 download and release notes](https://github.com/JiangNanGenius/floe-agent/releases/tag/floe-mac-v1.11.35)

You need an Apple silicon Mac running macOS 15 or later. Start with an empty folder and a short sample that contains no private data.

## Install or upgrade from Bridge

- **Already using Floe Bridge or Floe Agent?** Save your edits, let terminal jobs finish and choose Check for Updates in the app menu. Open the Agent window and check the version and existing pairings. The native Agent works without a second Bridge installation.
- **First installation** — Expand Assets on the release page above and choose the Mac app package. Open the download, move the app to Applications and launch it. If only a menu bar icon appears, open the Agent window there.
- **Connect a model** — Add a provider and model in Settings. Ask it to reply with “Ready” before trying a file task. Check tool support separately.

## Make a checklist you can verify

1. Create `meeting.txt` in your empty folder with “Draft due Friday. Lin owns illustrations. Budget pending.” Select the folder as a project and start a regular conversation there.
2. Ask “Read meeting.txt. Make a table of tasks, owners and dates. Mark missing details as pending. Save actions.md beside the original and keep the original intact.”
3. Review any requested directory, command and destination. Commands run directly on your Mac. If an unexpected path appears outside the project, ask the assistant to stay in the project.
4. Open `actions.md` in Finder. Check that Lin owns only the illustrations and that the budget has no invented amount. Close and reopen the file and check the original.
5. In the same conversation ask “Add a final column quoting the supporting text.” Check that the same file changed.

## Find the original from a phrase

In 1.11.35 or later, go to **Settings → Memory → Background sources and memory**. Select just the sample project. Once indexing finishes, search for “Budget pending” and open the match. Select a regular conversation to find and return to individual messages too. Temporary chats are excluded.

| Symptom | What to try |
| --- | --- |
| Words in a scan are missing | Search by filename. Content search covers text, code, PDFs with text layers and DOCX, XLSX and PPTX files. |
| Semantic search is unavailable | Try a distinctive phrase. Check that the source is selected and indexing is active. Rebuild the index if needed. |
| The assistant needs another project | Review the source and approval request. Full Access still respects source selection and macOS permissions. |
| You need a break from indexing | Pause it. To remove the local search data, clear the index. |

The index stays on your Mac. Retrieval by the assistant can send matching excerpts to the current model. Auxiliary summaries are off by default. Check the model and possible costs before enabling them. Compare each suggestion with the source before saving it as a memory.

## Resume interrupted work

Switching back restores your reading position. Use the down arrow for the latest reply. Open the context ring to distinguish reported usage from live estimates.

After an interruption, inspect the last tool result and open the destination file. If a safe checkpoint is available, switch models in the composer and choose Continue Task. If the file exists, ask the assistant to start by checking it. Verify uncertain sends or uploads at the destination before retrying.

## Decide what to remember

In a regular conversation, say “Skip memory for this turn”, “Pause memory for this conversation” or “Resume memory”. Skipped turns stay excluded when you resume. Pausing memory keeps the conversation in history. To exclude it from source search as well, check its selection in the source list.
