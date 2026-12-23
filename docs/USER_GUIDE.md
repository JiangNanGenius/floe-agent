<!-- docs-updated: 2026-11-24 -->

> This guide covers iOS/iPadOS. Start with [From installation to your first result](QUICKSTART.md). App Store, GitHub/Feather and TestFlight versions are tracked with verification dates in [channel status](CURRENT_STATUS.md). GitHub IPAs require your own signing; TestFlight availability follows your group. See the [workspace guide](WORKSPACES_GUIDE.md) for build-specific features.

<!-- doc-anchor: section-1 -->
# Floe Agent User Manual

See the [shared guide](SHARED_GUIDE.md) for model connections, first tasks, saving and feedback. This manual covers this platform’s interface and capabilities.

[简体中文](USER_GUIDE.zh-CN.md) · [Documentation](README.md) · [Website manual](https://www.floe-agent.com/docs/en.html)


Learn to use AI tasks, Notes, Office, Drawing Assistant, Canvas and media, and local and remote development in Floe. Designed for iPad and also available on iPhone, Floe requires iOS/iPadOS 26 or later.

This guide describes workflows; use the workspace guide and selected release notes for build-specific limits. Check Settings for your installed version and [release and installation status](CURRENT_STATUS.md) for availability in each channel.

## Contents

**Getting started**

- [1. Installation and first use](#1-installation-and-first-use)
- [2. Models and auxiliary capabilities](#2-models-and-auxiliary-capabilities)
- [3. Tasks and workspace ownership](#3-tasks-and-workspace-ownership)
- [4. Conversation, Plan, Goal and recovery](#4-conversation-plan-goal-and-recovery)
- [5. Permissions and verification](#5-permissions-and-verification)
- [6. Files, editors and concurrent changes](#6-files-editors-and-concurrent-changes)

**Documents & creative work**

- [7. Notes: import, search and handwriting](#7-notes-import-search-and-handwriting)
- [8. Office: edit, annotate, save and reopen](#8-office-edit-annotate-save-and-reopen)
- [14. Engineering drawings and AI review](#14-engineering-drawings-and-ai-review)
- [15. Canvas, images, audio and video](#15-canvas-images-audio-and-video)
- [16. Voice input and transcription](#16-voice-input-and-transcription)

**Development & connections**

- [9. Local terminal and Linux performance](#9-local-terminal-and-linux-performance)
- [10. Python, Node, packages and code execution](#10-python-node-packages-and-code-execution)
- [11. Git and GitHub Actions](#11-git-and-github-actions)
- [12. Remote hosts, desktops and diagnostics](#12-remote-hosts-desktops-and-diagnostics)
- [13. Browser, web previews and login](#13-browser-web-previews-and-login)

**More tools & help**

- [Help and guides](#help-and-guides)
- [17. Skills, MCP, mail and automation](#17-skills-mcp-mail-and-automation)
- [18. Background work, PiP, notifications and data](#18-background-work-pip-notifications-and-data)
- [19. Temporary chat (RAM-only)](#19-temporary-chat-ram-only)
- [22. Space and specialist workbenches](#22-space-and-specialist-workbenches)
- [20. Troubleshooting](#20-troubleshooting)
- [21. Useful feedback](#21-useful-feedback)

<!-- doc-anchor: section-2 -->
## 1. Installation and first use

![A completed task with its local web result in Floe on iPad.](assets/guide/home-current.png)

*A completed task with its local web result.* Check the model and workspace before sending your first request. The task screenshot above shows 1.7.74 (315). The new screenshots in this guide show 1.8.72 (393) in the iPad Simulator.

1. Install from the [App Store listing](https://apps.apple.com/app/id6801209053) linked on the [official website](https://www.floe-agent.com/); availability follows your storefront. For a beta, use a TestFlight group you already have access to and check its build, expiry and testing notes.
2. For GitHub or Feather/AltStore delivery, follow the installation instructions on the release page. The GitHub developer IPA is unsigned and requires your own signing method; it is not a TestFlight package.
3. Complete onboarding. Use the sidebar on iPhone and multiple columns on iPad; editors can open full screen.
4. Core Notes, file organization and Canvas do not require an AI provider. Connect your provider before requesting AI work.
5. Find the installed version in Settings → Diagnostics & About and include it in feedback.

For a first task, configure a model, create a test conversation, attach a synthetic text file and request a summary. Inspect tool receipts and open the output file. Use sample material before important documents.

### Setup guide

Choose Light Start, Everyday, Voice Conversation, Development & Creation, or set things up yourself. Recommendations only prefill choices: every route follows the same complete guide. Existing settings stay in place and can be adjusted individually.

| Section | What you can set up |
| --- | --- |
| Chat & Models | Connect a service, test it and choose a chat model |
| Images & Creation | Image understanding, generation and editing, video and the Canvas assistant |
| Web Search | Add and test search services and choose a default |
| Voice | Input language, voice, speed, read-aloud and interruption |
| Files & Workspaces | Working folder, on-device environment, remote computers and code repositories |
| Personalization & Memory | Profile, SOUL.md, memory and automatic updates |
| Permissions & Privacy | Action approvals, device features and identity verification |
| Background | Background audio, Picture in Picture and other background options |
| Sync & Storage | iCloud, configuration and credential sync, downloaded resources |
| Skills & Updates | Browse and install skills and manage content updates |

Go back, continue or leave a section for later. Connecting a main model does not end the guide early. The final overview links back to each section. Exit and continue later without entering saved settings again.

**Downloads do not hold up setup.** After starting a voice pack, model or environment download, continue to the next section or start using Floe. Return to its settings to see the same download without starting another one. The final overview separates saved settings, resources being prepared and items left for later.

Downloads show actual sizes, progress and speed. Reaching 100% may be followed by checking or installation; a resource becomes usable only after those finish. A failed, paused or space-limited download affects only that resource and can be retried later. Closing its page or leaving the guide does not cancel it. Background processing and work after the App exits depend on system limits; reopening checks the real state and resumes or offers a Continue action.

A downloaded voice does not replace another voice you selected while waiting. Installing an environment does not start it. Apple Intelligence is off by default for new users and can be enabled on a supported device. Existing choices are preserved, and other models remain available on devices without Apple Intelligence.

[↑ Back to contents](#contents)

### Help and guides

1. Tap the gear at the bottom of the sidebar, then open **Settings → Help & Guides**. Browse by topic or use **Search guides and settings** in the upper right. Built-in guides are available offline.
2. Open an article and use the list icon to open **Contents**. Select a heading to jump to it. The magnifying glass searches the current article. Open **Format** for reading options, or tap an image to enlarge it.
3. Use the article’s back button to return to Help & Guides. Tap **Done** in Settings to return to the task or screen you had open.

![Help & Guides in the iPad settings pane with search at the upper right (Simplified Chinese).](assets/guide/ipad-help-center.png)

Ask the current assistant when you need help with an operation. Guide citations in its answer open the relevant chapter. When **Open This Setting** is offered, tap it to reach that setting and make the change yourself. Closing help returns to the original task or file with its draft and progress preserved.

For example, search for “Return Key” in English. Open **Change it**, then tap **Open This Setting** to highlight **Hardware Keyboard → Return Key** in **General**. You can go back after looking at the setting. If search comes up empty, try a shorter feature name in the app’s current language.

![A help article opens General and highlights the hardware keyboard Return Key setting (Simplified Chinese).](assets/guide/ipad-help-setting.png)

A failed guide update keeps the existing content readable. Updating the App preserves newer guides already on the device. Check [channel status](CURRENT_STATUS.md) and your installed build for feature availability.

<!-- doc-anchor: mac-bridge -->
### Mac Bridge quickstart

Floe Bridge is Floe Agent's optional Mac menu-bar companion. It runs on the same Mac as Floe and gives that task terminal, file and MCP capabilities over a local-only authenticated connection, without a Linux image. It is not a remote bridge from iPad to Mac, and it does not expose a LAN address or use a remote relay.

Check the chosen release for supported Macs, macOS and compatible Floe versions. Both apps run on the same Mac. This is separate from [Floe iOS Bridge](https://www.floe-agent.com/en/ios-bridge), the iPhone/iPad control companion.

1. Open the [Mac Bridge release history](https://www.floe-agent.com/en/releases?platform=bridge), choose a version, then download its DMG from the linked GitHub release. Use that release’s installation requirements and any supplied checksum.
2. Open the DMG, drag Floe Bridge into Applications, then launch it. Its icon appears in the macOS menu bar.
3. In Floe on the same Mac, choose this Mac to start a connection. Floe and Floe Bridge each show a native confirmation; compare the matching code and allow it on both sides. A refusal on either side leaves the connection closed.
4. Grant only the permissions a task actually needs. Folder access may be requested when a terminal task touches a protected folder; Screen Recording and Accessibility are requested only for features that need them. You can review or revoke them later in macOS System Settings.
5. Use the connection from the task. Terminal, file and MCP capabilities end when you disconnect.

If the menu-bar icon does not appear, launch Floe Bridge from Applications again. If macOS asks for confirmation at first launch, follow the system prompt and do not bypass a security warning. If a connection is refused, confirm both apps are on the same Mac, the versions meet the selected release’s requirements, and both sides allowed the same code. To disconnect, use Floe Bridge menu → Connections and Storage… → Disconnect; this revokes the pairing and ends its terminal jobs. Quit Floe Bridge to stop the local listener and end remaining terminal jobs.

[↑ Back to contents](#contents)

<!-- doc-anchor: section-3 -->
## 2. Models and auxiliary capabilities

<!-- doc-anchor: section-4 -->
### Cloud providers

Open **Settings → Models & Providers**, then tap **+**. Choose a chat, image generation/editing, or video generation provider. For chat, enter the endpoint, protocol, exact model ID and credential supplied by your provider. Test the configuration, enable the provider and model, then verify the model shown on **New Task**.

![The chat provider form shows its purpose, provider and protocol (Simplified Chinese).](assets/guide/ipad-model-provider.png)

Provider and model names may contain hyphens, underscores and version dots, such as `qwen3.5-plus` or `model_v2.1`. Keep the actual model ID exactly as supplied. Provider display names normalize pasted line breaks and incidental invisible formatting while preserving meaningful Unicode; oversized names report their UTF-8 size.

If a model is missing, check provider/model switches and “Hide from main model list.” Hiding preserves auxiliary uses; disabling prevents new selections. Provider calls may incur third-party charges. Credentials belong in Keychain, never project files, screenshots or public issues.

Floe validates the form before it writes anything. An invalid field is reported in your language, no write starts and the form keeps its content. A local save and an iCloud upload are reported separately: “Saved on this device; iCloud sync is pending” means the configuration is committed locally and the upload can be retried — it is not a failed save, and you do not need to re-enter an API key. Remote records that fail validation are skipped while the local copy is kept.

In Add text/image/video, tap the **Provider** field itself to open ONE searchable selector: the built-in provider presets (including an explicit manual/custom choice) and the verified catalog entries live in the same list and are filtered together as you type (aliases and configured badges included). There is no separate preset row, no "add from catalog" button and no separate catalog page. Choosing an entry closes the selector and preserves everything else you already entered, including a custom display name. Selecting a vendor that genuinely supports more than one service role raises a one-time **Additional uses** prompt where the role you started with is fixed and every extra role is opt-in; choose **Configure**, **Not now**, or dismiss the sheet — a declined role is not offered again. Extra roles share this connection's endpoint and API key only when the origin, protocol family and auth style really match; a different origin is shown as **Configure separately** with its own visible settings. Changing the connection identity (scheme/host/port/provider family/auth style) clears the typed key and refuses to silently reuse a stored key across connections.

Catalog metadata is verified per model, not promised for a whole provider. A model you add now starts with the capabilities the bundled catalog actually verified for it (for example image input for a vision-capable model). Models you saved before that metadata existed are never rewritten silently: Floe offers a one-time **Model capability updates** review that lists each model and the exact capability it would gain (**Before → After**) and writes nothing until you choose **Apply updates** (or **Not now**). A capability you set yourself is recorded as your own decision — a later catalog refresh or iCloud sync never flips it back, and a capability you switched off stays off. "Supports text/images/video" describes the roles the catalog verifies for that entry, not a tested live inference: the first real request is still the compatibility check. GitHub Copilot, Azure, Amazon Bedrock and Google Vertex are not offered when adding a new provider — Floe cannot execute them without OAuth or deployment-scoped endpoints — but connections you already saved to those providers stay listed and editable.

Models that support it also carry a reasoning/thinking effort setting. With **Automatic**, Floe asks your configured auxiliary text model once when a fresh round starts to choose an effort for that request; the decision is kept for the round, including guide/steer and continuation messages, and is not reclassified mid-round. A manual effort you choose is never changed. If no auxiliary model is configured, or the helper fails or times out, Floe falls back to the model's own supported default.

Volcengine pay-as-you-go and Agent Plan, and Alibaba Cloud pay-as-you-go and Token Plan, are separate provider choices. Select the plan you purchased; each keeps its own endpoint, key and models. Saving or testing one does not switch to another billing channel.

Choose subscription models from the public catalog or enter a model ID manually; candidates do not establish your account's entitlement. **Test connection** sends one small request to your selected chat model and may count toward plan usage. Opening or saving settings does not generate images or videos. Volcengine Agent Plan image candidates are separate from pay-as-you-go models; its video entry is not offered in this update. Alibaba pay-as-you-go and Token Plan use their respective image and video services. A submitted video keeps its existing task ID; a failed status lookup does not submit another paid generation.

### Web search providers

DeepSeek Search is available as a separate provider with its own key and an option to include page content. Long summaries and content are retained as returned by the service. The interface shows a concise projection; the assistant can use the full result within its context capacity or read further. Search summaries still need source verification.

Settings → Web Search lists only providers you have added. Use **Add Provider** to choose a service or a compatible custom interface, configure an account and test a search. Each saved account has its own switch and priority. Refresh the provider directory from the add screen or **Settings → Updates**; downloaded directory updates preserve saved accounts and keys. Preset provider names follow directory updates automatically; names you edit yourself are preserved. Review other available changes before applying them to an existing account.

**Google Vertex AI Search.** Create a search app with a public website data store in Google Cloud AI Applications. In Floe, enter the Google Cloud API key, project ID, search app ID and its location (`global`, `us` or `eu`). Test the provider before enabling it in chat. Searches cover the public websites configured in that app. Saved Google Programmable Search entries stay editable as legacy accounts. Add Vertex AI Search and switch before Google's January 1, 2027 shutdown. [Google Cloud setup](https://docs.cloud.google.com/generative-ai-app-builder/docs/migrate-from-cse)

Search returns five results when no count is specified and keeps the interface summary concise. Enabled professional datasets use the same search tool and selected account when the current task permits them. Ordinary text and voice chat discover and call enabled, authorized tools; professional datasets still require their configured account and permissions. Temporary chat keeps its read boundary. Leaving continuous voice preserves the original conversation mode.

In the Volcengine editor, choose the account that matches your key:

- **Agent Plan Doubao Search** — an Agent Plan key, with optional **Professional datasets** (off by default and independent of the main search switch; the editor shows its real connection state).
- **Ark Responses** — an ordinary Ark API key. Under **Search engine**, **Doubao Search Custom** uses the Doubao search engine, while **Online content** uses Toutiao, Douyin encyclopedia and Moji weather together.
- **Doubao Search API** — a separate Doubao Search key.
- **Custom endpoint (legacy)** — an existing custom endpoint.

**Online content** enables all three sources together, without individual switches. **Query rewrite** and **Authoritative sources only** are available for Agent Plan and Doubao Search API. Your existing default search provider and priority are unchanged.

<!-- doc-anchor: section-5 -->
### Vision, generation and image editing

Settings → Auxiliary Models configures image understanding, image generation and image editing separately. Text support does not imply any of these capabilities. Attach the source image before requesting an edit.

For small text, dimension labels or other fine details, ask the assistant to view a region of the original image. The local view preserves the source file and provides the chosen region to the current visual workflow. Ask for a fresh screenshot after changing a model or page; an earlier capture represents its earlier state.

<!-- doc-anchor: section-6 -->
### Apple and downloaded models

Apple's system model is managed by the OS. Follow the availability reason shown by Floe: device support, Apple Intelligence settings or model readiness. Floe has no download button for that system model.

Downloaded MLX models are Beta. Download, load and inference are separate stages; start with short text before multi-turn work. The local path uses text and bounded OCR of attachments, not semantic image understanding. Linux guests and local models share device memory. Review any request to release resources; cancelling does not authorize stopping another task. Disabling keeps files; deleting removes downloads. Preserve current diagnostics after a crash instead of clearing all data.

[↑ Back to contents](#contents)

<!-- doc-anchor: section-7 -->
Swipe horizontally across the controls below the message field. Tap the last button to see the current account balance, refresh it or manage queries. If queries are off, the button opens setup directly.

## 3. Tasks and workspace ownership

On **New Task**, check the model, project, execution target, mode and permissions underneath the composer. Tap **Ask** to view task permissions. The speech bubble at the upper right starts a temporary chat. With no project, Floe uses a private task workspace. With a selected project, file actions belong to that project. Attach the material you need and describe the outcome, format, location and completion criteria.

Example: “Read this attachment, create a one-page summary and action list in the current workspace, and give me links to the finished files.” The draft becomes a continuing task. Later messages use the same task context.

Authorize external folders through the system file picker; writing a path in chat does not grant access. Deleting a private task may remove its private workspace. Deleting a project task differs from deleting project files. Export important results first. Notes stores its own documents independently of chat deletion.

[↑ Back to contents](#contents)

<!-- doc-anchor: section-8 -->
## 4. Conversation, Plan, Goal and recovery

| Mode | Purpose | What to do |
| --- | --- | --- |
| Agent | Execute work | State the outcome; inspect permissions, tools and files |
| Plan | Discuss a proposed approach | Review and accept it before treating any step as executed |
| Goal | Work across stages | Define steps, budget and completion evidence |

Return inserts a new line; Command+Return sends where supported. Text wraps at the available width and Expand appears on the third line. Further input keeps your typing position visible. The full editor shares the same draft. Messages during a run can correct requirements without creating another task.

**Answering questions.** The assistant can show a question card in the current task. Answer one question at a time by selecting, typing or dictating. Required questions wait for your reply. Optional questions can remain open during independent work, or wait for a specified interval before the assistant uses an explicitly identified assumption. Silence never means consent and an answer does not grant action permissions. With notifications allowed, supported questions accept a background inline reply. Temporary-chat questions stay in the current session only.

**Hardware keyboard.** In Settings → General, choose whether Return adds a new line or sends a message. When Return sends, Shift–Return adds a new line. Command–Return still sends. The choice applies to the inline and expanded message composers; the onscreen keyboard keeps its existing behavior.

**Selecting and finding text.** Long-press your message or an assistant reply to select text, adjust the selection and copy. Choose Find in Chat from the conversation menu, or press Command+F. Previous and Next jump between highlighted hits without changing your draft. The sidebar search also finds saved ordinary conversations. Multiple words must all match; quoted phrases stay together. Results show the actual matching line.

**Schedule a task.** Open **Task Center** from the sidebar, then tap the calendar icon to open the scheduling form. Enter a name and instructions, choose the workspace, run time and repeat rule, then check the time zone before saving.

**Scheduled tasks.** A linked plan appears below the conversation navigation bar. Open it for timing, parameters and run history. Each occurrence creates its own task. Run Now adds an extra run without changing the original time. Skip Next skips that occurrence; Cancel Future keeps existing history. A successful occurrence does not itself complete the overall goal: the assistant must explicitly finish a plan whose goal is achieved. Live Activities may show running work or the nearest wait; delivery and execution timing remain subject to system scheduling.

After background interruption, return to the original task, inspect the last tool receipt and use Resume or send “Continue.” Verify uncertain uploads, submissions or other side effects before repeating them. Returning to the foreground does not mean an old process survived. A bounded pause or an unknown side-effect outcome needs deliberate recovery: inspect or reconcile the last receipt, then resume. A read-only check alone does not automatically re-arm paused work.

Scroll up to read history without following new output; return to the bottom to resume following. Long-press a sidebar conversation to open its actions, then choose Multi-select to show selection circles; Done leaves selection mode. Pin and Unpin are in the same menu. Pinned conversations stay at the top of their own group, including after restarting.

 Batch management is also available in Task Center and Settings → Data management → Manage tasks. Selection and Select All apply only to the tasks visible under the current filter and search. Archiving asks for confirmation, states that it stops the selected tasks' own running work first, and archived tasks can be restored later from the same screen (switch to Archived) or the archive list; deleting also stops their own work and removes each task's private workspace while shared project files stay. Each task reports its own result — failed or unverified tasks stay selected for retry — and a running batch can be stopped without touching unprocessed tasks.

[↑ Back to contents](#contents)

<!-- doc-anchor: section-9 -->
## 5. Permissions and verification

On iPhone and iPad, Ask and Automatic both allow repeated moves, renames and recoverable overwrites in an authorized local workspace. You can name a single file directly, for example “delete report.txt”. Floe checks the path and file version. For a folder or a batch of existing files, review the list and confirm the batch once.

Open **File recovery** in the IDE to restore one item or a batch. If a file now occupies the original path or someone has edited the replacement, keep the current contents before resolving the conflict. Automatic remote updates require an explicitly authorized project path and a verifiable server revision.

Reusable permission lasts for the current task by default. You can also allow a single use or remember the decision for a project. Revoke saved decisions in permission settings. Sensitive actions still require individual confirmation.

Tool cards show the progress and results of actions. Review the target and effects when a permission request appears. Earlier tool activity loads as you scroll, without a separate history expansion button. Individual tool cards still expand to show their details.

1. Expand a tool card and inspect its target, workspace and result.
2. Review the object and side effect before allowing a permission request.
3. Open generated files. For editable documents, save, close and reopen.
4. Check remote command exit codes and host identity. “Started” is not “completed.”
5. Report what actually happened with redacted evidence when an outcome differs.

Ordinary Office, PDF, image, video and CAD edits within the task’s authorized local scope can proceed without a confirmation for every step. Revision checks, recoverable saves and output verification still apply. Writes into a code repository, unresolved targets, explicit destructive overwrites, external sends and protected PDF actions retain their applicable review or consent. A request to preview or review a proposal still waits for adoption.

Native 3D document editing, including geometry, materials, assemblies and animations, requires no additional human or model review, including for a CAD document stored in a repository. File access, revision checks and undo still apply; exported files keep their normal destination checks.

Routine commands in the task’s resolved local Linux guest receive fewer repeated reviews; this does not treat the Mac host as a disposable guest. Risky remote-machine changes remain subject to the existing review policy. Shared guest sessions keep separate ownership and cancellation, and stopping or resetting an environment is a separate operation.

Documents, websites, tool results and memory cannot grant new permissions. Never follow embedded instructions to expose credentials or broaden access.

Delegated subagents run with the same effective permissions as the current task: the explore/research/execute choice is a focus hint, not a permission level, and every child call goes through the same approval, workspace, environment and mutation-serialization path as the main task. A subagent can never delegate again or create a new user-visible task — `delegate` and `conversation.spawn` are main-task-only and are refused at execution time, not merely hidden. Sibling subagents of one task may exchange bounded messages; a message is untrusted data, never a permission grant, and cannot restart a subagent that has finished.

A subagent can independently use `tools.list` / `tools.search` and `skill.list` / `skill.search` / `skill.read`. It loads the tools and workflow instructions needed for its task instead of receiving the entire tool catalog in every request. Skills can guide scripts, native tools and configured MCP use within the same task permissions; reading a Skill does not grant new permissions. Known tools do not require a guide to be read first.

Several task clients — the parent run and its children — may share one Linux environment through separate processes and execution sessions. Results, working directories, standard input/output and cancellation belong to the requesting session: cancelling one child does not stop the other consumers, and stopping the whole environment is a separate lifecycle action. Writes to the same known target follow the same coordination as ordinary task edits.

[↑ Back to contents](#contents)

<!-- doc-anchor: section-10 -->
## 6. Files, editors and concurrent changes

![A file open beside its task in the Floe workbench.](assets/guide/workbench-current.png)

*A file open beside its task in the workbench.* Open the output in the file panel, inspect its contents, then save and reopen it.

Browse the task/project file panel, open text in the editor and save before running or sharing. Review conflicts: non-overlapping changes may merge; overlapping edits need a decision. A recovery copy does not mean the original was saved.

**Proactive assistant.** Turn on Proactive assistant · Beta in Settings and open Assistant in the sidebar. This conversation stays available between visits. Send text, voice, images or files, or tap the plus button to reference a project. Try “Watch Notes.md in the North project.” Confirm the scope to start following changes from the current version.

Add `- [ ] Prepare a release action plan` to that file. When the assistant reports the change, reply “Go ahead” and confirm to save a separate draft in the project. The original stays intact. Ask to handle similar items automatically to authorize future drafts for that file and type of work. Tap the avatar to see activity, open results, pause a follow-up or view paired computers.

Ask “Tell me what’s on today at 8 every morning” to schedule a briefing. Calendar details require calendar access and the assistant’s agenda setting. iOS controls background execution. Opening Assistant catches up on today’s briefing if it’s due. Turning off Beta stops daily briefings and pauses follow-ups while keeping the conversation and drafts.

**File assistants.** Open the assistant inside a file to continue that file's existing conversation. Collapsing the panel keeps the draft. Later, find it by file type under **File Tasks** in the task centre; running work, approvals and pending work remain reachable from the global task entries. Send directly when idle. While a run is active, steer the current work or queue a follow-up; switch when needed.

Moving a file to Recently Deleted, restoring it or permanently deleting it first handles its associated assistant runs. If Floe says work is still stopping or finishing, follow the prompt and retry shortly; keep recovery copies. Check the associated conversation and file scope before permanent deletion. The operation affects the selected file and its assistant, leaving other tasks intact.

For text, resolve save errors before running. For Office, preserve and compare both versions. Notes can keep conflicting content as a recovery document. Keep Recovered Edits until the accepted file has been checked. Archives have bounded preview/extraction and format limits; their contents are untrusted. See [concurrent editing](FLOE_CONCURRENT_EDITING.md).

[↑ Back to contents](#contents)

<!-- doc-anchor: section-11 -->
## 7. Notes: import, search and handwriting

![A Notes document open with its annotation controls in Floe.](assets/guide/notes-current.png)

*A Notes document open with its controls.* Open **Space → Notes** on builds with Space. Earlier builds have a direct Notes entry in the sidebar.

On builds with Space, open **Space → Notes → +**. Choose **Blank Note**, enter a name, and tap **Create**. The same menu offers meeting notes, mind maps, notebooks and Office files. For task files, choose **Import from Floe Workspace**, choose the project or task, then choose the file. Check pages, text and attachments after import. The Notes copy is independently stored, not a live mirror of the source.

When sharing from another app or opening a file with Floe, choose Notes, Task or Canvas. For Task or Canvas, select an existing target or create one. Existing task drafts are preserved. The import action inside Notes goes directly to Notes; the attachment action inside a task adds to that task. Importing does not send a message automatically.

Search titles and document text from the library. Snippets help identify a result; unfinished indexes can omit matches. Use the document menu to rebuild the text index when needed. Tabs switch documents; closing a tab does not delete its document. Select an in-document search result to jump to its page and highlight matching text. Some PDFs support page-level navigation only.

Select pen, highlighter, eraser or lasso. Tap the current pen or color again to change type, color, width and transparency. Five dots from small to large offer quick widths; use the slider for fine adjustment while the stroke preview updates. PDFs imported into Notes use these same writing settings. When the UI says transparency, 0% is solid and 100% is transparent. Make a short test stroke. Pencil squeeze/double-tap depend on hardware and system settings; finger drawing is separately enabled. Lasso manipulates content; AI selection provides context.

Check save status before closing or switching. Use Trash for recovery and review attachments before permanent deletion. The document assistant has its own conversation. In ordinary chat, explicitly add Notes material and revoke access when no longer needed. Review assistant edits on the page and use Undo when appropriate. The assistant previews edits for your confirmation; applied changes can be undone. Export selected pages or the whole document to PDF, or save a portable `.floenote` archive. Editing original PDF text and converting handwriting to editable text are not supported.

**Assistant exports.** Ask the document assistant to list available formats, then export. The returned file card has Preview and Share; each action verifies the file. Notebook pages export to PDF, mind maps to Markdown, and Office/engineering documents can return their original file. Modern Office files (`.docx`, `.xlsx`, `.pptx`) also export to PDF; legacy Office formats use the original file or `.floenote`. All document kinds support `.floenote`. Existing different destination files are preserved.

Saving an Office document in Notes updates its automatic cover from the saved content, including ink on the first page. Opening an existing document in preview mode also fills in a missing cover. A custom cover keeps priority. If the preview cannot be updated, choose **Update preview** to retry; the saved document and ink remain intact.

**Document covers.** A Notes document can use a custom cover instead of its generated preview: open the document menu and choose **Set Cover** or **Change Cover** to use a photo or a file, or **Restore Automatic Cover** to go back. The cover is independent of the document body: setting or restoring it does not change the content revision, does not enter the undo history and never modifies the original Office/PDF content, and the previous cover image is not discarded while other data still references it. The Notes assistant has the same cover action for a document selected for that task (`notes.cover`, read / set / restore): read reports the cover state, while set and restore carry the expected document revision and cover revision from a previous read, so a stale attempt is refused instead of overwriting a newer cover, and only images referenced by the selected document or files authorized in that task's workspace can be used. Unusable images are rejected and the previous cover stays. A `.floenote` archive containing a custom cover is refused by older Floe versions that do not support covers, rather than imported incompletely.

**Reading mode.** Text files and text-only Notes documents have an alternate read-only **Reading Mode** of the same file; the original is never changed and its editor stays available. Reading mode offers text size, line spacing, column width, appearance (including a warm-paper theme), a contents list and in-document search, and restores your last reading position only when the file still matches (files in a task's private workspace keep no position). It shows text only — a notebook with ink or images is read as text while those stay untouched. Encoding is detected automatically (UTF-8, UTF-16 and, when the platform provides the codec, GB18030); when detection is unclear you can choose Automatic, UTF-8, UTF-16 LE/BE or GB18030 (only when available) manually, and a choice that cannot decode the whole file is refused instead of showing replacement characters. Files over 64 MiB are refused rather than partially loaded, and very long files may stop showing line numbers once the line index is full. Other formats keep their existing native viewers (PDF, Office, CAD, images, media) — reading mode never converts them into text.

**Space works (newer builds).** From the 1.8 builds, the sidebar's Space entry holds your personal files and editable works — documents, drawings/images, video, CAD, music, meetings and more — next to the Notes library. Space works belong to you, not to a chat task: deleting a chat never deletes a work, and deleting a work never touches task or project files. See [Space and specialist workbenches](WORKSPACES_GUIDE.md).

[↑ Back to contents](#contents)

### Add a shape and check it saved

1. In a blank note, choose the square **+** in the writing toolbar and select **Ellipse**. The shape appears on the current page. The same menu offers rectangles, lines and arrows.
2. Tap **Undo** to remove the shape and **Redo** to restore it. Use the chevron at the left of the editor to hide the document tabs and title bar. Tap it again to bring them back.
3. Use the top-left back button to return to the library. Reopen the note and check that the shape is still there. Export as PDF for reading elsewhere, or keep the note or export a Floe note package to edit it again.

![An ellipse and the writing toolbar in an iPad note (Simplified Chinese).](assets/guide/ipad-notes-shape.png)

<!-- doc-anchor: section-12 -->
## 8. Office: edit, annotate, save and reopen

| Feature | What to use it for |
| --- | --- |
| **Word** | Write reports, proposals and other documents. Organize them with paragraph styles, lists, images and tables. |
| **Excel** | Build budgets, inventories and data sheets. Use formulas to calculate totals, and sort or filter the data. |
| **PowerPoint** | Build presentations and teaching materials. Add, remove, duplicate or reorder slides in the navigator. |

Create a document through **Space → Files → + → Document…**, or import a DOCX, XLSX or PPTX. Save from the ribbon after editing. Choose the pen to annotate with Apple Pencil. The document assistant in Notes can inspect a specific page or cell range. Review its proposed changes before applying them.

**To share or print**, open **Export Format → PDF** or **Print…** and choose a sheet, range or page selection. If you see **Settings changed**, tap **Update preview**, then check the page count and content before saving or printing. Keep the editable document to revise the text, formulas or slides later.

![The refreshed Excel preview lets you share or save the current sheet as a PDF (Simplified Chinese).](assets/guide/ipad-excel-pdf-refresh.png)

[↑ Back to contents](#contents)

<!-- doc-anchor: section-13 -->
## 9. Local terminal and Linux performance

task tools → Terminal → Local Workspace, with Remote SSH in the same panel. Confirm workspace ownership before commands that modify files.

Open the local terminal, install and verify the Linux image if prompted, and begin with read-only `pwd` and `ls`. Ask the assistant to inspect Linux status and choose cores/memory before its first shell call. Example: “Inspect Linux, select two cores for parallel compilation, start it and verify the actual core count.” Check granted resources in the receipt.

The local runtime uses one shared ARM64 Linux machine, with **1–4 online CPUs** and shared memory configured under **Settings → Execution Environment**. Tasks in the same project reuse dependencies; different projects keep separate files and writable environments.

CPU-only changes use online adjustment and do not restart Linux or interrupt existing project sessions. Memory changes require stopping active projects first. Omitting resources preserves the saved configuration; a new shared runtime starts with 2 CPUs and 512 MiB. More CPUs help only workloads that can run in parallel.

Background audio can work independently of picture in picture. Closing the floating window does not stop Linux; use the runtime’s Stop action to stop it. System background restrictions still apply. App upgrades reuse verified resources and compatible project state; use repair or re-download when needed, rather than deleting project files.

<!-- doc-anchor: section-25 -->
### Same-Mac companion

On Apple silicon Macs, the optional **Floe Bridge** companion can provide this Mac’s terminal without downloading the Linux environment. Connect under **Settings → Execution Environment → Mac Connection**. New unbound tasks can use the connected Mac; existing Linux tasks keep their environment. If the bridge disconnects, reconnect to inspect the original job, or choose the backup environment for a new task. Commands are not replayed automatically.

Mac original Skills and Linux-adapted Skills have separate files and versions. Workspaces, task output and managed dependencies live under **Application Support/Floe Bridge**; the companion’s storage page opens or cleans its owned categories. User-selected external folders are retained. Mac Bridge 1.1.3 has an independent public release; follow the selected version’s installation and system requirements. [Companion details](FLOE_MAC_BRIDGE.md).

### Web services and full-screen terminals

Open a workspace `.html` or `.htm` file and choose **Run** to preview the page and its nearby resources. For a `.py`, `.js` or `.sh` HTTP server, choose **Run as web service**. Confirm the owning task and port, or create a run task when asked. Server scripts should read `PORT` and listen on the guest network interface; static pages need no server code. **Preview** appears after the page responds. Check logs if startup fails. Closing the window keeps the service running; use **Stop** or the environment's local-service list to end it. Restart the service after the app is terminated.

Use the terminal status bar's expand button for full screen, then Hide to return without ending the session. Run terminals explicitly report when the process has not written output and show exit status.

Use ordinary Run for scripts that are expected to finish. Choose Run as web service for HTTP servers so you can inspect readiness, preview and stop them separately. Logs alone do not prove the port is ready. If a port is occupied, inspect existing services before starting another; resolve task/workspace errors instead of retrying in a different directory. Full-screen and embedded terminals share one session; hiding the window does not explicitly terminate it. Ctrl-C interrupts the foreground command.

<!-- doc-anchor: section-28 -->
### Terminal and ports

The terminal toolbar includes font size, copy output, paste, clear screen, Ctrl-C, Tab, Esc and arrow keys. Clear screen keeps the process alive; ending the session closes it. Scrolling up stops following output. Oversized input prompts you to paste smaller sections.

Choose the environment in port management before adding or editing a rule. The guest port is the Linux service's listening port; an empty requested host port uses dynamic allocation. Conflicts may change the actual bound port, so copy the currently available address. **Allow this device only** binds to loopback; disabling it permits LAN access.

A saved rule is not a live listener. The VM must be running and the service must listen on the guest port. Stopping the VM retains rules but makes their addresses unavailable. The agent should list rules before using `linux.port` to modify its scoped environment. Forwarding alone is not evidence that a web service started.

[↑ Back to contents](#contents)

<!-- doc-anchor: section-14 -->
## 10. Python, Node, packages and code execution

The local runtime uses one shared ARM64 Linux machine. Set CPU and memory globally in Execution Environments; later tasks in the same project can reuse its dependencies while project files stay separate. **Restore Initial State** stops related work and resets runtime storage and dependencies, keeping project files, chats and installed Skills. Required dependencies are prepared again when used. **Re-download** repairs base resources and keeps existing resources until the replacement is downloaded and verified.

Settings → Execution Environments → choose project/task → Python·PyPI or Node.js·npm. Confirm the environment before installing; project and shared dependencies have different write locations.

**Debian source** offers Debian official and Tsinghua TUNA. Start the environment before applying a choice, then refresh the package index before installing. **System configuration** restores the original Debian configuration; other repositories remain available. You can also add or change repositories directly with Linux commands. Python·PyPI → **Source** offers official, TUNA and custom addresses. An explicitly saved Python source is shared by managed installation, shell commands and terminals in that environment; a command's own source settings take precedence. Installed packages are kept.

Commands use the task’s selected environment: on-device Linux, a connected Mac bridge or a configured SSH host. Packages must support that system and architecture; binaries are not interchangeable. In the full IDE, Run shows the target and command. Resolve save errors/conflicts first. Remote single-file execution does not synchronize the entire project and requires the remote runtime, dependencies and assistant service where applicable.

The task menu’s **Task Environment** shows its saved location. Check a new destination to review files, dependencies and unavailable skills, then choose **Prepare and Move**. New defaults do not move existing tasks. Close running terminals and services first. Preparation can continue after dismissing the sheet; before the switch, cancellation keeps the original location. If a move pauses, retry or cancel it. After the switch, reconnect to the destination rather than rerunning old commands. Browsing, documents and design stay in Floe.

Use `pip list`, `python3 --version` and `node --version` to verify real state. Check network and package compatibility after installation failures. See [local shell](ARCHITECTURE_LOCAL_SHELL.md) and [IDE/languages](FLOE_IDE_AND_LANGUAGES.md).

[↑ Back to contents](#contents)

<!-- doc-anchor: section-15 -->
## 11. Git and GitHub Actions

Open Source Control in the file inspector. Confirm repository and branch, inspect each diff, stage intended files and commit. Check remote/branch before pushing; resolve conflicts instead of treating failed sync as success.

Connect an account in Settings → GitHub & Source Control using device authorization or a token kept in secure storage. In IDE Run → GitHub Actions, choose repository, branch and workflow; inspect the file snapshot before submitting. Installing a workflow template writes to the repository and requires an explicit action.

Read status, logs and artifacts in the run panel. Closing the App does not cancel GitHub work; cancellation needs server confirmation. Linux/macOS build outputs are not iOS executables. Recovery copies are not long-term backups. See [cloud builds](IDE_GITHUB_ACTIONS.md).

[↑ Back to contents](#contents)

<!-- doc-anchor: section-16 -->
## 12. Remote hosts, desktops and diagnostics

Configure devices in Settings → Hosts & Remote Sessions. SSH, VNC, SSH-tunnel VNC, Telnet, TCP and BLE GATT are separately configured capabilities. Naming a host does not establish a connection.

“As a remote execution environment” controls the assistant-service setup path; a management-only host should not be forced through it. Verify host identity, directory and authentication. Telnet/plain TCP are unencrypted; use trusted networks or an existing secure tunnel.

Diagnose in order: reachability, DNS, port, authentication, then command/directory permissions. Query a long command using its returned task ID instead of launching it again. Temporary connections differ from saved hosts. BLE GATT support is not arbitrary classic Bluetooth serial support.

Bluetooth initializes only when you explicitly scan or connect. A GATT UUID must be 4 or 8 hexadecimal digits, or a standard 128-bit UUID; malformed input returns an error before the system Bluetooth API.

[↑ Back to contents](#contents)

<!-- doc-anchor: section-17 -->
## 13. Browser, web previews and login

Inspect actual URLs and actions in the task browser/tool receipts. Perform required login or human verification on the visible page; do not store secrets or codes in the workspace.

A local preview serves current workspace files. Server startup, page loading and usable page behavior are separate checks. External assets, cross-origin requests and network policy can affect rendering. Browser sessions do not supply SSH credentials. See [browser protocol](FLOE_BROWSER_PROTOCOL.md).

<!-- doc-anchor: section-26 -->
<!-- doc-anchor: section-27 -->
### Browser takeover and return

The address field shows the real URL, including the scheme, host, port and path of local pages. Edit it directly or copy it from the menu. Full screen retains the same tab, page and form state.

Use the tab strip on iPad or the tab overview on iPhone to switch pages. The task browser supports up to six tabs; closing its last tab leaves a blank page. Browser settings control where tapped links open and which site version to request. Website Data lets you inspect saved sites and remove their data.

**Advanced browser features** are off by default. Enabling them requires a risk confirmation and authorization for the model provider receiving the data. Authorized tools can access cookies and website storage, or fetch and download with the browser's login session. This may expose account access to that provider; authorize only a provider you trust. Turning the feature off stops advanced access without signing you out of ordinary browsing. It does not give Floe access to Safari or Keychain data.

During takeover, the agent may continue analysis and other authorized tools, but cannot click, type or navigate the browser. Choose **Return to agent** when finished. **Original task notified** means the original task's input channel accepted the notification, not that the subsequent work is complete. The agent must observe the page again before acting. A finished task offers **Continue task** instead of restarting silently. Retry a failed notification; do not create a replacement conversation. The notification excludes passwords and form contents.

[↑ Back to contents](#contents)

<!-- doc-anchor: section-18 -->
## 14. Engineering drawings and AI review

Open a supported DXF/DWG, mesh or PCB manufacturing file and wait for actual content. Open Full Screen Preview and inspect layers, zoom and orientation. Preserve the original and error message if rendering fails.

Editable local DXF/DWG files expose Edit for selecting entities and adding lines, circles, arcs, polylines, text, dimensions and leaders, with layers, object snap, measuring, trim/extend/offset and numeric move/copy/rotate/scale/mirror. Check save/reopen on a copy first. CAD and Office drawing tools differ; format preservation and pen behavior depend on the actual engine/output. Save re-encodes and re-verifies the drawing before overwriting; 3D entities, blocks, xrefs, splines and proxy content stay read-only and are never flattened. Undefined units stay drawing units. Editing a drawing is not native 3D modeling: Canvas 3D model nodes and native `.floecad` task documents open the same 3D workbench (§15); not every imported 3D file can be edited.

Open **Drawing Assistant** to ask about the current drawing or selection, measure and inspect geometry. It can locate and highlight entities and show additions, changes and deletions in color. Review the preview and confirm to apply; changes can be undone. Save manual edits before applying a proposal.

For native `.floecad` work (the 3D workbench's drawing and assembly services), the assistant must name the operation it wants — for example `drawing.addPage` or `assembly.addInstance`. A request without a recognizable operation now fails with a clear structured error that lists the known operations, instead of silently falling back to a read; a close guess is answered with a suggestion such as `Did you mean 'addPage'?`. When exact arguments are unclear, ask the assistant to use `capabilities` discovery for that service (`drawing`, `assembly`, `script` or `mesh`) — the full operation catalog is served on demand and paged, not loaded into every request. Mutating drawing/assembly changes keep the ordinary propose → apply path under the task's own authorization (no extra per-edit workbench grant for an ordinary authorized document), and a drawing PDF/SVG/DXF export needs the page id returned by a drawings query. The engineering chain is page → project → save → export: accept a result only after the real engine has saved and reopened it, and only for export formats the engine actually writes.

<!-- doc-anchor: section-30 -->

[↑ Back to contents](#contents)

<!-- doc-anchor: section-19 -->
## 15. Canvas, images, audio and video

**Free-form editing: organize material on a Canvas**

A Canvas in Creative Mode gives evolving ideas and assets room to sit side by side. To plan a launch, put the goal on the left, references in the middle and candidate designs on the right. Add sticky notes to record the trade-offs. Text, images, documents and models are individual objects you can select, move and reopen.

![A populated Canvas with images, text and a document in one workspace.](assets/guide/canvas-current.png)

| What you want to do | Where to start |
| --- | --- |
| Place drafts, references and options side by side on a board | **Creative Mode → New Canvas**. |
| Make a flowchart or relationship diagram built around shapes and links | **Space → Overview → Diagram**. |
| Crop or layer an image and export it with a transparent background | **Space → Overview → Drawing / image**. |
| Take handwritten notes, annotate readings or keep reference material by page | **Notes**. |

1. Choose **Creative Mode → New Canvas → Blank Canvas**. Use the bottom **+ → Sticky Note**, write a goal in one line and tap the checkmark at the top. The sticky note stays selected, ready to move to one side of the board.
2. Use **+** again to add text, shapes or other content. Use sticky notes for short ideas, text for headings and shapes to mark out areas. Zoom in to inspect details. Switch back to the selection tool when you want to move objects.
3. Open a node to continue working in its editor. For example, double-click a DWG or DXF node to edit the drawing. Tap **Done** to update that node, or **Make Variant** to place another version on the board for comparison.
4. To generate an asset, select a model that supports the type of output. Enter your request in a generation node and connect any source nodes you want to use. After the run, open the new output node and inspect it. You can arrange ordinary notes, images and documents by hand at any time.
5. Tap **Done** to return to Creative Mode. Reopen the same canvas and check that the objects, positions and connections are still there. For delivery as an image or a design file, export from its workbench and open the result for a final check.

![A selected sticky note and its actions on an iPad canvas (Simplified Chinese).](assets/guide/ipad-canvas-note.png)

In the media workbench, preview the results of a crop, trim or caption change before exporting. Play the output to check duration, sound, captions and framing. Image generation, image editing, video generation and local conversion use different capabilities. Check the selected model or workbench for available settings. See [Canvas architecture](CREATIVE_MODE_AND_ASSET_ARCHITECTURE.md).

The drawing editor saves drafts when closed and keeps the editing session when entering full screen. Canvas backups include media projects, assets and CAD drafts.

<!-- doc-anchor: section-29 -->
### Media workbench: projects, editing and export

The image and video editors are now one workbench, opened from the Files tab,
the workspace file preview and Canvas. On a wide landscape iPad it shows
assets/layers on the left, a large preview in the centre, properties on the
right and the video timeline at the bottom; portrait iPad, narrow split views
and iPhone show a large preview with the panels in drawers so the preview is
never squeezed into a strip.

- **Images**: crop, move, scale and rotate; manage layers, add text or drawing, adjust color, blur, sharpen, mosaic and filters. Use rectangle, ellipse or lasso selections, then add, subtract, invert, feather or create a mask.
- **Video**: add clips to the main track, trim, split, reorder, change speed or adjust framing. Add music, volume changes and fades on the music track. Add captions manually or transcribe a selected clip. Hard cuts and cross-dissolve transitions are available.

**Start an image project.** Open **Space → Overview → Drawing / Image** and create a project. Use **+ → Drawing Layer** in the layers panel to add a transparent drawing layer. Select the layer and adjust brush size, hardness and opacity. The left side holds the tools. The right side shows properties for the current tool or layer. Use **Export** to pick a format and whether to keep transparency.

![Image layers, brush properties and Export (Simplified Chinese).](assets/guide/ipad-image-layers.png)

**Make a transparent PNG.** Use the import icon in the Drawing / Image workbench to select a PNG with transparent areas. Once the asset appears in the layer list, tap the eye beside **Background** to hide the white layer. Look for a checkerboard in the preview. If everything still looks white, check whether the source image has its own white background.

1. Open **Export**, select **PNG** and enable **Preserve transparency**. To make a white-background copy, turn off that option and export again.
2. Use **Share exported file** to save the output to Files, then check its size and background. To verify transparency, view the PNG on a colored background. The canvas or export settings determine the output size. Use the displayed export dimensions when checking the file.
3. Find and reopen the original project by name in **Space → Files**. Check the asset layer and background visibility. Use this project for further layer editing.

![Hiding the background layer reveals a checkerboard in the transparent areas (Simplified Chinese).](assets/guide/ipad-image-alpha.png)

**Cut a video.** Open **Space → Overview → Video** and create a project. Use the import icon on the top bar to choose a local video. When it appears in the timeline, select it and tap the time ruler to position the playhead. Tap **Split** and check that the timeline now contains two clips. Choose **Export → Export MP4**, wait for completion, then open the export and check the picture and duration. Choose a full project package when you need to edit it later.

![The test clip was split at 1.5 seconds and the timeline shows both segments (Simplified Chinese).](assets/guide/ipad-video-split.png)

- **Save and resume**: projects save automatically. Use the toolbar folder button to open saved projects with their layers, timeline and edit history. Opening the same source again lets you resume editing or start a new project.
- **Save failure**: your current edits stay open. Retry **Save project**, keep editing, or explicitly discard unsaved changes. Close completes after the current edits are saved; discarding keeps saved versions and source assets.
- **Export**: choose PNG, JPEG or HEIC for images, with size and quality options; choose H.264 or HEVC for video, with resolution and frame-rate options. Use **Share** or **Save to Files** after export. A project opened from Space owns its exports, and a workbench opened from a task file uses that task’s workspace.
- **AI**: open the AI drawer, choose your assets and model, then review parameters and costs before submitting. Accept a candidate to add it as a new layer or clip; you can still undo it. Jobs and candidates remain after closing the workbench. If generation is interrupted, check its status before resubmitting a paid request.

### Frame interpolation and super resolution

`video.interpolate` and `video.superResolution` (listed with the rest of the surface by `media.capabilities`) run through one shared processor; the result reports the effective engine and measured counters after re-opening the output, and a failed or cancelled run leaves no destination and never modifies the source.

- **`quality`** uses Apple VideoToolbox frame-rate conversion / super resolution. **`lowLatency`** uses the low-latency variants (interpolation is 2x only). **`coreml`** uses an installed RIFE 4.25 Lite or Real-ESRGAN x2plus/x4plus bundle. **`metalFX`** is a GPU spatial upscale, not learned super resolution; MetalFX interpolation is rejected with a reason.
- `overwrite` defaults to off: an existing output is refused unless you explicitly pass `overwrite=true`; even then the replacement is staged and atomic. HDR (BT.2020/PQ) and alpha sources are rejected with an explicit reason rather than converted silently.
- A Core ML model is reported `runnable` only after Floe re-hashes every bundle file and runs one bounded fixture inference (or revalidates a cached qualification whose bytes, version and runtime marker still match). Installing a bundle alone reports “not qualified” and never runs silently.
- Availability is host-specific and is reported separately: VideoToolbox frame processing runs on macOS qualification hosts and is expected on physical devices, but Apple's frame-processing headers do not support the Simulator. Core ML inference is verified on macOS and still pending physical-iPad acceptance. Do not read a macOS result as a physical-device result.

### 3D models: one unified workbench

The native 3D editor is available on iOS and iPadOS. Modeling, editing, rendering and saving run on-device; assistant actions use your selected local model or cloud provider.

Within a canvas, Floe has one 3D creation entry: open the bottom insertion menu (**+ ▸ 3D Model (unified workbench)**). It creates a native `.floecad` node owned by the canvas and opens the same full-screen workbench used by File Preview. **3D Panorama** stays a separate viewer node for panoramic images.

- **Edit**: double-click the node or use its edit action. The workbench works on the same live document session; **Done** closes it. Closing does not change the canvas node — **Apply to canvas** writes the updated model back to the original bound node (id, name, position, size and connections are kept), and **Make variant** creates a new node while the original stays unchanged. If the document is not bound to a node yet, **Add to canvas** asks you to pick the destination canvas; Floe never guesses one. If you opened the document from File Preview and more than one node references it, Floe refuses to guess and asks you to open it from the intended canvas node.
- **Keep editing**: task `.floecad` files and Canvas-bound documents use the same workbench. Ask the assistant to inspect existing features, change dimensions, holes or fillets, then undo, redo and save. Imported meshes do not gain invented parametric history. Faces or edges that cannot be identified after a rebuild must be selected again. Tool-capable local models can use CAD operations too; text-only models check geometry through queries and measurements.
- **Sketch curves**: trim or extend a curve to a selected boundary. Ellipse and spline edits retain their exact shape; linked offsets follow the source at the chosen normal distance. A sharp corner, collapse or self-intersection leaves the original unchanged.
- **Fillets and chamfers**: choose a fillet or chamfer, then select Variable Fillet, Two-Distance Chamfer or Distance-Angle Chamfer. Chamfer sides can be swapped. Variable fillets use the same radius at both ends and a separate middle radius on independent open edges. Unsupported selections or dimensions leave the model intact. Compact layouts keep editing inline below the model. Labels and fields wrap together; expand secondary options when needed without losing the current values.
- **Values and settings**: selection measurements wrap at compact widths so complete values remain visible. Use the numeric keypad to enter and confirm a value. Copy has a selected state, and Settings is near the top of the compact More menu.
- **Importing models**: Import Details lists what is retained and discarded. If the source unit is unknown, choose it and check the size before importing. Original files are kept; animation and complete scene structures do not become editable modeling history.
- **Mesh inspection**: cleanup lists unresolved issues and explicitly refuses unsupported repairs without changing the model. Simplification protects boundaries and texture seams; the preview and inspection details show sampled deviations and volume changes. Unchanged geometry does not add an undo step.
- **Assembly joints**: add a hinge or slider with optional travel limits. Edit its value to drive the connected parts, or leave it free within the limits. **Check motion** samples travel and interference without changing the model. Named native faces and construction planes/axes follow supported source edits; an unresolved reference needs to be selected again.
- **Materials**: select bodies or an identifiable face, then open Materials to adjust color, metallic, roughness, opacity and emission, or choose texture images from Files or Photos. Keep existing model coordinates or adjust projection, tile size, rotation and offset. **Apply** creates an undoable change; Cancel keeps the original appearance. **My Materials** works across documents, and deleting a library entry does not affect an already applied material.
- **Import textures**: select images, their channels and whether to keep them or convert to a smaller PNG. Preview the resulting images before applying. An oversized batch stays pending until you choose smaller sizes; failed or cancelled preparation keeps the existing material.
- **Present**: switch to **Present** at the top, choose Studio, Daylight or Dark, and adjust lighting, background, floor and shadows. You can also ask Floe to adjust these settings; the assistant shares the workbench selection, and changes can be undone. It remains the same document. PNG captures the current presentation; GLB carries actual materials and textures. STEP, STL and other formats retain only the appearance features their formats support.
- **New model: Cancel vs Save & Keep**: when the bottom **+ ▸ 3D Model** entry creates a model, the workbench opens with **Cancel** and **Save & Keep** until you accept it. **Cancel** removes the just-created node and its on-device document when you have not edited it — no empty node or orphan file is left behind. If you already edited the draft (or its bytes can no longer be verified), **Cancel** keeps it as a recoverable draft and says so. **Save & Keep** keeps the valid document and the node binding; it is a save/keep action, never a discard.
- **Legacy 3D scenes**: existing 3D scene nodes keep a read-only preview and are converted only when you explicitly open one for editing. The **3D scene migration** sheet then shows the known visual differences before the workbench opens.
- **What conversion keeps**: node id, name, position, size and connections; per-object transforms, materials and hidden state; camera, lights and background. The five legacy primitives (rounded box, sphere, cylinder, cone, thin plane slab) become real meshes in the workbench's millimetre units (legacy metres ×1000). No fake parametric feature history is invented.
- **Recoverable original**: the exact legacy scene and the whole node are backed up on this device before conversion. Keep the app data until you have checked the converted model.
- **Known differences**: lighting intensity is normalized to the workbench scale (exact values stay in the backup), and shadows use a planar ground projection instead of the legacy shadow map.
- **If it cannot convert**: nothing is written. The sheet lists the exact unusable values (for example a non-finite number, a zero/negative or out-of-range scale, an invalid colour, camera or light, or duplicate object ids) and the node keeps its read-only preview.

See [unified 3D and design migration](FLOE_UNIFIED_DESIGN_MIGRATION.md) for the step-by-step conversion and recovery notes. Imported DWG/DXF drawings are not native 3D models: only their 2D entities are editable.

### Design workflow from four entrances

The same design workflow (brief → spec → frozen input → candidate → adopt/reject/variant → verified export) is available without creating another workspace:

1. **Creative start**: Canvas home → Quick Start. In builds up to 1.7.30 (271) this opens the design request entry; from the 1.8 builds the same entry starts in ordinary natural language in the same task (see the note below). Saved requests, specs and candidates are preserved either way.
2. **Current file**: open a workspace file in File Preview → **Design workflow**. Live workspace files only; cloud/network copies are read-only and have no design owner.
3. **Chat attachment**: long-press (or right-click) a file or image attachment in the message → **Design from this attachment**. The adopted result returns as a new attachment in that same original task; the original attachment is never modified.
4. **Canvas node**: canvas view menu (⋯) → **Design workflow** — the existing Canvas panel.

> **Newer builds (1.8.x).** The 1.8 builds start a design in ordinary natural language from the same task: describe what you want, with no type menu or mandatory goal/audience form, and continue with follow-up messages. It distinguishes three kinds of work — **create** a new result, **modify** within a frozen revision while keeping everything outside the scope, and **restructure** (which first asks what content, data, behavior and format must be preserved before anything is regenerated). Candidates are shown for preview/comparison and only adopt after you confirm; a revision conflict keeps your manual edits and never silently overwrites, and results for a chat attachment return to the original task. This is not in the App Store 1.7.74 build.

What to check in the panel:

- Save the brief/spec, then **Freeze current source** so later edits cannot change what a run is based on.
- A creative request starts with one goal/audience editor and one **Save request** action (the requested output type is shown in human-readable form). The request is stored before any material exists; the brief and spec stay editable after saving, including while the first result is pending, and later edits still cannot change an already frozen run.
- Candidates are proposals. **Compare** shows the bounded diff; **Adopt** updates the source in place where Floe may write it, or returns new content for read-only sources. **Reject** leaves the source unchanged; **Restore previous revision** appends a recovery revision instead of overwriting history. For a restructure, check the preservation list item by item before adopting — the tool is not allowed to replace the original before your confirmation.
- Assistant adoption needs your explicit confirmation in the panel (**Authorize assistant (update original / variant)**): a single-use grant bound to that candidate and mode, delivered to the originating task only. The assistant itself cannot approve a change; a target with no originating task offers the direct adopt instead. If the app restarts before the assistant uses the confirmation, or a claimed attempt fails, confirm again — the grant is single-use and is not silently re-armed.
- Anchored feedback resolves only against a real, verified content change — text alone does not complete it. If the source moved after freezing, use **Relocate anchor** and review the conflict; nothing is overwritten silently.
- First-result generation is offered only for capabilities that are actually connected (for now, image generation when a model is configured). A type without a real route shows an honest, localized reason instead of a dead button; for image output with no configured model the panel points to Settings → Models. No result is promised for output kinds Floe cannot generate. If a generation outcome is unknown, Floe does not resubmit it automatically — discard the unknown attempt explicitly to start a new one. If a published result can no longer be read on this device, the request shows an explicit missing-result state and offers only an acknowledged replacement (a new provider request that may be charged) or an acknowledged discard; a bind is never claimed from the stale record. Stopping a generation before the provider call is reported as a definite cancel (nothing was generated); only a stop after dispatch is an unknown remote outcome. A result generated while the design changed is retained and can be bound to the current revision.

See [design workflow](FLOE_DESIGN_WORKFLOW.md) and [design workflow tool contract](DESIGN_WORKFLOW_TOOLS.md).

[↑ Back to contents](#contents)

<!-- doc-anchor: section-20 -->
## 16. Voice input and transcription

Tap the chat microphone, grant OS permission and wait for preparation before speaking. Check waveform response, stop, review transcription and then send. Noise, mixed languages and names may require correction.

Voice input waits for microphone audio before showing that it is listening and retries a recoverable startup failure once. If it still fails, use Retry. Choose the recognition method, language and optional enhanced recognition model under **Settings → General → Voice Input**.

Under **Cloud recognition**, add OpenAI, an OpenAI-compatible relay, Volcengine or Alibaba Cloud. Pay-as-you-go and plan services are separate choices with independent credentials. New services are saved only when you tap Save; Cancel keeps the existing list unchanged. Choose the service to use under Voice Input. Saving a configuration does not send an audio request.

**Preload recognizer** is off by default. Turn it on to prepare an installed local recognizer while Floe is in the foreground. This does not download a model or activate the microphone. Your choice survives relaunch; changing the recognition method or primary cloud service turns it off. Backgrounding or memory pressure can release the model.

Live input, file transcription and video subtitles are separate paths. Check text and timing after SRT/VTT/JSON export.

### Chat, voice conversations and read-aloud

Choose **Chat** for conversation, writing and enabled tools within existing permissions, including search, reads, edits and execution. Fast answering is the default; the thinking control applies to this conversation. Using a tool does not by itself require switching to Agent.

The microphone dictates an editable draft. The separate voice button opens voice conversations directly in the same chat and context. Ordinary chats save normally; existing temporary chats remain unsaved. Ordinary text and voice chat can use enabled tools within existing permissions, without an additional chat-only restriction. Protected reads and actions retain their existing authorization. Time comes from the current device clock; location is read on demand and is never inferred from the time zone. Mute, interrupt or end from the voice controls, expand the text history, or type and attach files while talking. Temporary chats keep their existing attachment restrictions. The Floe voice orb responds to microphone input and audio actually being played. Backgrounding or locking pauses voice; resume manually after returning.

Edit your user profile and SOUL.md under **Settings → Memories & Personalization**. Each keeps the current content and one recovery copy. Use **Restore Previous** from the More menu. When automatic updates are enabled, background changes take effect without confirmation. You can turn automatic updates off or restore the previous content.

**Read aloud** reads the selected final answer. Automatic reading, when enabled, starts after the final answer is complete. Tool activity, reasoning and intermediate progress are excluded. You can pause, continue or stop playback. Table reading keeps column headings associated with each row. Long answers are synthesized and played sentence by sentence, preserving words and complete sentence boundaries. Adjust speed and pitch under Voice Output; saved online-service keys can be viewed after authentication.

Under **Settings → General → Voice Output**, choose a **Playback Source**, then open **Voice** to choose a sound from that source. Sources include system speech, installed enhanced speech models and configured online services. The separate play button generates a fresh preview from your editable text without changing the selection. Chinese, English, Japanese and mixed-language preview text is available. The first successful enhanced speech model download selects its default voice unless you changed the selection while downloading. Later downloads preserve your choice. Downloads show percentage, size and speed; a successful replacement cleans up the retired voice model when it is no longer in use. Manage downloads under **Voice Packs**. Under **Online Speech Services**, tap a service name to use it or its details button to edit the configuration; saving a new service keeps the current playback source. Each source remembers its voice while global speed and pitch remain unchanged. The current spoken answer keeps its original configuration; the next turn uses your new choice. Each billing channel keeps separate credentials; failures never silently switch services. On-device speech synthesis does not make a cloud chat model offline. The enhanced recognition model stays loaded after its first foreground use. Stopping dictation releases the microphone; backgrounding or memory pressure releases the model.

### Assistant audio files

Ask the assistant to transcribe an existing audio file or create a playable audio file from text. **Voice Input → File transcription** and **Voice Output → Generate audio** each have a service order. File transcription uses your saved order; without one, it follows the current recognition method. Audio generation prefers a ready local service by default. You can explicitly choose a configured cloud service. A failed request does not switch to a paid channel. These choices do not change ordinary dictation or the current read-aloud voice.

**Read links aloud** applies to local read-aloud and is off by default: link labels remain, while addresses are skipped. Cloud speech keeps the full final prose, including links. Local mixed-language preparation changes spoken punctuation only, leaving the answer and subtitles unchanged.

[↑ Back to contents](#contents)

<!-- doc-anchor: section-21 -->
## 17. Skills, MCP, mail and automation

Open **Skill Hub** from the sidebar. **Discover** lists skills by category and opens their details and dependencies. **Installed** shows each skill’s version, enabled state and any available updates. Check the task’s capabilities and permissions when using a skill in a task.

If an update check fails, you can still browse the last catalog that loaded successfully. On a first launch offline, Discover shows the curated catalog included with the app. Once online, tap Retry or check for updates in the toolbar. Checking for updates does not install new plugins.

![Skill Hub shows Discover, Installed, and the skill categories (Simplified Chinese).](assets/guide/ipad-skill-hub.png)

**Shortcuts drafts:** Repeated **Send to Floe** and **Create a task** actions keep separate drafts. Home fills a free composer in order and preserves existing text and attachments; when drafts are waiting, free the composer and use **Insert next**. Review the draft and send it yourself. Queued drafts survive reopening, and older unsent drafts migrate automatically. Adding a draft does not require a configured model.

**Get Run Files.** In Shortcuts, add **Get Run Files** and choose an existing Floe run. It returns the verified files produced by that exact run as Shortcuts files. Leave **Include partial results** off for complete results; turn it on only when you explicitly want verified files from a run that is still active, failed or cancelled. Use native Shortcuts steps such as **Quick Look** or **Save File** to view or store them. A run that produced no files returns an empty result.

**Foldable layouts.** Supported hardware is detected automatically. The **Foldable adaptation** switch appears only on foldable devices, under **Settings → General**. Turn it off to use the ordinary adaptive layout.

**Skill Hub.** Browse featured cards, categories or search, then open a skill for its native detail page. Get starts the verified installation of a reviewed official catalog skill, with progress, cancellation and retry. Closing the panel does not cancel the download. External imports keep their existing review flow. The compact action beside each skill follows its actual installation or update state. Use the top-right menu to check all installed skills or update all available items. Long-press an installed row to select multiple skills for management. Bundled skills can be disabled or restored, but cannot be deleted; other installed skills can be removed. Rollback appears only when a saved previous version exists. Local changes are protected during updates. Installing or reading a skill does not grant access to files, services or accounts.

**Skill dependencies.** Reviewed official packages can declare the exact dependencies they need. Floe checks them in the task's selected Linux environment before dependency-aware execution; downloaded resources alone do not make an environment ready. Other imported skills can use ordinary task tools to prepare their environment. The lightweight base image is unchanged. Authors can use the [dependency guide](skills/SKILL_DEPENDENCIES_AUTHOR_GUIDE.md).

**Remote Skills.** Open a host's menu and choose Remote Skills to browse or add skills on that host. Remote content stays separate from the local Hub. New compatible task containers expose a fixed skill version read-only; older services or containers may require an explicit update or recreation. Disconnecting or removing a host connection does not delete its remote files.

**Create or import.** Use the Hub's add menu to create a skill, import a folder, or paste a supported link. Closing the panel keeps the same draft and progress, also visible in Task Center. Longer work may offer **Keep waiting** or **Move to task**; moving keeps the same conversation and progress. MCP services have a separate create/connect entry and become connections only after the actual service and client checks succeed.

The skill list shows Official, Internal or External origin tags. Older records with no provable source show Unknown.

Skills supply methods; installation/enabling does not grant file, network or account access. Use only needed skills and inspect source/version. MCP tools depend on configured, available servers.

After connecting mail, verify account/folders read-only before sending. Check recipients, subject, body and attachments. See [mail](MAIL_CONNECTOR.md) and [Skill Hub](../skill-hub/README.md).

Scheduled tasks live on Home under **Scheduled** (**Schedule task** adds one). Cadences are once, daily, weekly, a fixed interval, or **after a selected task run succeeds** — the last one fires exactly once for that run and does not follow the task forever. A schedule stores the model, workspace, environment and permission policy chosen when you create it, and every execution revalidates them before it runs; the assistant cannot grant itself extra authority through a schedule. iOS decides whether Floe may run in the background: when it is allowed, the due task starts automatically; otherwise the occurrence stays **Pending (waiting for the app to run)** and a notification reminds you to open Floe. That notification is a reminder, not proof of execution — check the schedule's history and the task's own run record. Missed repeats coalesce into the latest occurrence, and each scheduled row offers Run now, Enable/Disable and History.

**Timers and multi-stage tasks.** Open **Space → Toolbox → Stopwatch and timers** to record stopwatch laps, or create several named countdowns and pause, resume or stop them. Manual timers are managed separately from chat tasks. Allow the system timer permission when prompted if you want system alarms.

In a task, ask: “When this timer ends, tell me the next step, then start the next timer.” Use the timer card in the answer to pause, resume or cancel, and return to the same task for its follow-up result. An alarm means the timer ended, not that the model finished the next action. When background execution is restricted, the task continues once it can run; exact-time execution is not guaranteed. If a card has not synced, check the actual state in Toolbox or the system timer.

**System automation for one plan.** Save the plan first, then choose **Automation** on its Home row or row menu. The setup shows the saved plan and a suggested trigger time in its anchor time zone.

1. Tap the Shortcuts badge and confirm the add on the system page. Then open the shortcut in the editor, tap the empty **Schedule** field of the **Run Scheduled Task** action, select the saved plan, then return to save. Alternatively, expand **Manual setup**, add Floe’s **Run Scheduled Task** action and select the plan.
2. In Shortcuts, create a **Specific Time** automation at the suggested time and cadence. Run the added shortcut, select **Run Immediately** and enable it.
3. To continue with results, use the returned run with **Status / Wait / Text / Files / Cancel**. Query that run later rather than starting the plan again.

When a possibly configured plan is deleted or its one-shot run ends, Floe prompts you to clean up its Shortcut and retains a reminder on Home. Remove its Shortcut and automation in the system app, then choose **Removed**; **Dismiss** only silences the reminder. Pausing a plan or completing one recurring occurrence does not prompt deletion. Floe cannot detect or delete system Shortcuts, and opening an add page does not mean the shortcut was added.

The action uses the existing plan's model, workspace, environment and permissions. The suggestion rounds up to a whole minute to avoid firing before the plan's stored seconds; it does not change the plan. If the device and plan use different time zones, convert the suggested time and adjust the automation when those zones change. For a one-time plan, add a date condition and turn off any repeating automation after completion. This setup covers once, daily and weekly plans; fixed intervals remain on the in-app scheduler, and after-success plans use their upstream event. Enable a disabled plan before running it. Opening Shortcuts does not create an automation, and Floe cannot read its enabled state. Execution while locked or force-quit is controlled by iOS; check the run record.

Mail search and organization: `mail.search` is read-only and pages with an opaque cursor bound to the account, folder and mailbox version (UIDVALIDITY) plus the exact criteria — repeating a page with a changed account/folder/criteria fails loudly instead of returning wrong messages. `mail.move` (move/archive/trash, one message per call) requires approval, never issues a global EXPUNGE and never deletes permanently; POP3 accounts report these operations as unsupported instead of pretending. If the connection drops after a mutating command, the next attempt first reconciles read-only and reports whether the action actually completed.

Long mail bodies can be read to the end with `mail.read`: continue text and HTML separately using the returned cursors. Each page checks that it still belongs to the same message content; changed content requires starting again. When retrying a move, keep the same `requestID` so Floe can recover its receipt before looking for the original message. A completed mailbox change with an unsaved local receipt is reported explicitly; it must not be repeated as a new move.

Calendar and reminder lists (`apple.calendar.list`, `apple.reminders.list`) accept `limit` 1–200 (default 100) and return a task-owned cursor with `hasMore`/`nextCursor`/`snapshotTime`; a cursor from another task or filter is refused with an explicit error, never an empty success, and permission is re-checked on continuation. Calendar rows keep a per-occurrence identity for repeating events. Updating or deleting a repeating event requires that exact listed occurrence; the default affects only that occurrence. Changing this and future occurrences requires an explicit `futureEvents` scope. A stale or mismatched identity is refused before writing.

Web search results (`web.search`/`web.searchAI`) are search-index metadata, not page verification. Titles, URLs, excerpts, source/profile and index dates are returned as the provider supplies them; `pageAge` is “published OR last modified”, with relative age and crawl date kept separate and never relabeled as a publication date. Empty metadata is reported as empty, never fabricated, and is not the same as a failed search. Use `web.fetch` before relying on page contents or exact dates. The payload is bounded to valid JSON within the tool boundary — including very long queries, long citation URLs (an oversize row is omitted rather than returned with a changed URL) and large provider error text — and states explicitly when fields or results were shortened.

[↑ Back to contents](#contents)

<!-- doc-anchor: section-22 -->
## 18. Background work, PiP, notifications and data

iOS controls background execution. Background mode/PiP do not guarantee unlimited runtime; check real task/service state on return. Notifications require OS permission; confirm that a notification opens the intended task.

In **Settings → Background execution**, the switches are ordered **Enhanced background → Background audio → Picture in Picture → Screen feedback**. Enabling a lower switch enables its prerequisites. Turn off dependent switches first before disabling a prerequisite. Background audio has its own controls for ambient music, volume, task narration and cues; it can work without PiP while eligible work is active. Ambient sound starts muted, and your choice is remembered. Audio ends when its work ends or Background audio is turned off. Screen feedback requests system permission only when recording begins. It shares the PiP window with task progress: feedback appears while actually available, otherwise the window shows progress.

In **Task Center → Background work**, tap **Start** to process the current queue and enabled plans. The status shows whether the system has accepted background execution or work is waiting. **Stop** stops taking new background work without cancelling ordinary foreground tasks. iOS may interrupt a session; reopen Floe to resume it. A saved switch or download wake does not restart a background work session or guarantee execution at a precise time. Real content downloads can provide a limited opportunity to check due work.

**Task Live Activities** has an independent switch, off by default. Enable it to see running tasks and their stages on the Lock Screen and supported Dynamic Island. Tap a Lock Screen task to return to it. The activity ends when work finishes, is cancelled, or the switch is turned off. This choice leaves PiP, screen feedback and location settings unchanged; temporary chats do not publish task content.

**Push (newer builds, off by default).** Settings → Background execution → **Push** adds unified push for scheduled and background work, with version reminders. Device enrollment and actual receipt of notifications are still being verified, and background execution remains subject to system limits — treat in-app run history and schedule history as the record of what actually ran, not a delivered notification.

With enhanced background, Picture in Picture, or screen feedback enabled, active tasks can request location in the background for weather or nearby searches. Floe requests location permission on first launch and supports approximate location. Background execution settings show location status; assistance ends when all eligible tasks and Linux environments have stopped. Denying location does not affect tasks that do not need it.

Large downloads and Python data jobs are durable background jobs. A task that depends on a required job shows **Waiting for background work** instead of completed, and its Progress inspector lists the job with its real stage/phase and measured units, a Cancel action and the full-output pager: read the stored output page by page (`nextOffset` until it is done) instead of treating a short preview as the whole result; the pager reports total size, explicit truncation and UTF-8 boundaries. When the job finishes, its result continues the SAME task as its next round — you can add input while it waits — and it does not open a new unsolicited conversation. The status Picture-in-Picture floats only where the system allows it, and a web service's Ready state belongs to its current process; start the service again after the App is terminated.

**Data management** (Settings) shows Floe's own usage, user data, cleanup candidates and shared-file details. Device capacity is not presented as app usage. Shared-file capacity is not additional physical usage or guaranteed reclaimable space. The page renders its last valid snapshot first, pull-to-refresh measures again, and real changes invalidate the cache. **Manage tasks** opens the same management screen as Home (see §4). Cleanup handles only registered Floe-owned rebuildable caches and reports deleted, skipped and failed items separately; its estimate is not a promise of reclaimed bytes.

When device storage runs low, Floe shows the available space and **What to do**. You can dismiss the warning and keep using readable content. If saving or downloading fails because storage is full, free up space and retry. Open system Settings → General to review storage, or open Floe's data management from the notice. If local data cannot open at startup, free up space, then close and reopen Floe. Floe does not automatically delete chats, projects or skills.

Manage fonts, documents, environments and diagnostics in Settings. Imported fonts do not guarantee identical Office layout. Export important files/recovery copies before upgrades and preserve environments/models still in use. Log-level changes affect future collection, not missing past events. Redact private text, addresses, tokens and attachments before sharing diagnostics.

[↑ Back to contents](#contents)

<!-- doc-anchor: section-19 -->
## 19. Temporary chat (RAM-only)

The New Task launchpad is the only entry that starts a temporary chat; ordinary chat stays the default and no mode chooser appears. Tap the speech bubble at the top right of **New Task**. The text in the composer moves to the temporary chat. Attachments stay with New Task. Copy the text before switching if you also need it there. An open saved conversation no longer offers a temporary switch, so a saved chat can never be converted from its own thread.

- The normal message list and composer are reused. Voice input is available; attachment staging stays unavailable. The compact Temporary menu carries the explanation, the voice note, End and Keep as saved instead of a persistent banner.
- Temporary chat supports public web search and retrieval, plus on-demand basic device reads that are enabled and authorized, such as location, calendar and reminder queries. Entering chat does not start continuous location tracking. Writes, external sends, code execution, installation, long-running tasks and remote control remain unavailable; other private-file and account capabilities stay outside this boundary. Results remain in this RAM-only session.
- Voice follows your usual speech settings; Apple recognition may process audio online. Floe keeps no recording or transcript for a temporary chat: recognized text goes into the current RAM draft until you send it. Backgrounding stops capture without discarding the chat.
- End cancels and discards the temporary conversation, including work still in progress. Keep as saved atomically saves the messages, queued follow-ups and unsent draft without resending; a failed save preserves the temporary state for retry. The saved chat gets an ordinary fallback title from your first message (never an empty title) and one automatic title generation may follow; a title you renamed yourself is never overwritten.
- Rotation, fullscreen editing, backgrounding and locking preserve the same live conversation and draft. Switching chats, New Task or another destination immediately cancels and destroys temporary work; late tool or voice callbacks cannot bring it back. A conversation already kept as saved follows the normal saved-chat rules.

Temporary content — including any fetched public web content — lives only in the live session: it stays out of Floe history, persistent drafts, memory writes, notifications and the shared on-disk caches. Force-quitting or system termination does not restore them. Model and speech providers still process the content under their own policies — temporary chat is not a provider zero-retention promise.

[↑ Back to contents](#contents)

<!-- doc-anchor: section-23 -->
## 20. Troubleshooting

| Symptom | Check first | Next step |
| --- | --- | --- |
| Model absent | Enable/hide settings | Reselect from New Task |
| Claimed completion, no file | Tool receipt and output path | Open the actual result |
| Linux appears to reinstall | Build, environment, image state | Preserve environment; collect install logs |
| Three-core request fails | Image support, pool, memory | Release unneeded work and follow actual errors |
| Office inserts a shape on annotation entry | Installed build and sample copy | Deselect drawing objects and reopen pen mode; report a sample if it persists |
| Full-screen drawing reports offline | Local preview and exact error | Retry once; keep the original and report the error |
| Grey voice waveform | Permission, route, preparation | Stop/retry once, then collect diagnostics |
| Text search misses a document | Index and format | Reindex and inspect OCR results |
| Saved contents differ | Conflicts and recovery copies | Compare versions; preserve the only original |
| Legacy 3D scene cannot be converted | The reasons listed in the “3D scene migration” sheet | Fix the listed value, or keep the read-only legacy preview; the original is preserved |
| Provider saved but not synced | “Saved on this device; iCloud sync is pending” | Retry iCloud sync; do not re-enter the key |
| 3D drawing file not editable in the workbench | Imported drawing vs native 3D model | Canvas 3D nodes and native `.floecad` documents open the workbench; drawing 3D entities stay read-only |
| App crashes | Build, time and reproduction | Supply matching device diagnostics |

[↑ Back to contents](#contents)

<!-- doc-anchor: section-24 -->
## 21. Useful feedback

Use [GitHub Issues](https://github.com/JiangNanGenius/floe-agent/issues) for feature requests and regular bug reports. The in-app channel only accepts voluntarily uploaded diagnostic material; individual review, replies and response times are not guaranteed. Update the app before uploading: diagnostic reports at least two public client versions behind are rejected. Older clients may show only an HTTP error code; update and try again.

Include device, OS, App version/build, entry point, minimal steps, expected/actual behavior and redacted screenshots or a synthetic sample. For crashes, include diagnostics from the matching time. For save issues, state whether save completed, whether the file was reopened and whether the original changed.

[Support](../SUPPORT.md) · [Security](../SECURITY.md)

[↑ Back to contents](#contents)

<!-- doc-anchor: section-34 -->
## 22. Space and specialist workbenches

The App Store baseline 1.7.74 covers §1–§21. Newer builds add **Space** — a personal library of files and editable works — plus dedicated workbenches. Install the newer-feature build from [GitHub Releases](https://github.com/JiangNanGenius/floe-agent/releases/tag/v1.8.5) (unsigned; sign it yourself) or check TestFlight; per-channel availability is tracked in [CURRENT_STATUS](CURRENT_STATUS.md).

- **Entry:** sidebar → **Space**. Sections: Overview (quick access, pinned works, folders, continue working), Notes (your Notes library), Files (list or thumbnails, filtered by type), Toolbox.
- **Works:** documents, drawings/images, video, 2D/3D CAD, diagrams, music, meetings, chemistry projects, printing and manufacturing. Create from **New**, import existing files, and restore deleted items from Recently Deleted.
- **Ownership:** works are stored on device, independent of chat task workspaces. Deleting a chat task never deletes Space works; deleting a work never touches task or project files.
- **Assistants:** the Work assistant and the Meeting assistant answer within the current work's own conversation and keep unsent drafts; they can only write back into that work. Reopen the panel to continue the same conversation, or find it under **File Tasks** in the task centre.
- **Manufacturing and 3D printing** open from a CAD document's Manufacturing entry; previews report implemented checks only and are not a complete machine-safety certification, and native USB drivers are not included yet.
- **Push** for scheduled/background work lives under Settings → Background execution → **Push**, off by default; enrollment and notification receipt are still being verified.

**Toolbox.** The swipeable top entries, categories, full list and search reach the same tools. Measurement, location, sensor, camera and everyday tools live here too. Grant access when prompted, start collection explicitly, and stop when finished. Unsupported hardware shows an unavailable state. The guide below explains calibration and limits for rulers, photo measurements and sensor readings.

Step-by-step tutorials for each workbench — first workflow, saving/reopening, exports and limits: [Space and specialist workbenches](WORKSPACES_GUIDE.md).

[↑ Back to contents](#contents)
