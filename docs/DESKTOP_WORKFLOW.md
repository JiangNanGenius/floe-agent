# Turn meeting notes into a handoff you can verify

[简体中文](DESKTOP_WORKFLOW.zh-CN.md) · [Linux host CLI](LINUX_CLI.md)

> **Next release preview** — These Windows and Linux desktop updates have not been publicly released.

## 1. Check the project and keep the original

Create a file named `brief.txt` in an empty folder you control. Give it two lines.

```text
Pine Grove exhibit draft due Friday. Lin Yue owns illustrations.
Budget unconfirmed. Do not contact the client.
```

Open or add the project in the sidebar. Open an editable local conversation in that project. For a new project, choose a configured model and send “Reply only with Ready” to establish the conversation. Type “Keep every unresolved item” in the composer. **Leave it unsent** so you can check what happens to your draft.

- **Windows** — Open the project files in the workspace. Use **Open in File Explorer** to compare the address bar with the project path.
- **Linux** — Use **Open in File Manager** on the project or **Show Containing Folder** in a file preview. The latter opens the parent folder. If the folder does not open, check that a file manager is available, then check project access and whether the file moved.

When projects share a name, compare their paths. Use an editable local draft in the original project for this exercise. Temporary chat and remote tasks have different controls.

## 2. Bring text into the draft

Open `brief.txt` in the project file pane or the folder in Space. Select the first line.

| What you need | Windows | Linux |
| --- | --- | --- |
| First line only | Choose **Insert text** with the line selected | Choose **Append selection** |
| A short file in full | Clear the selection and choose **Insert text** | Choose **Append full text** for plain text. If only **Append preview** appears, check what the preview contains |
| A previous message | Right-click your message. Choose **Reuse message**, **Add to draft** or **Add selection to draft** | Open the message menu. Choose **Reuse in draft** or **Append to draft** |

Check the composer. Your opening instruction and the first line should be there, with the same attachments and no new message in the conversation. Append the second line. Remove any duplicates before sending. If another app edited the file, reopen it and select the current wording. If the full file is too long on Linux, select a shorter passage.

## 3. Read the plan before running it

Choose **Plan**. Add this request to the draft and send it.

> Check brief.txt and propose a plan for handoff.md. Group the notes by owner, deadline and unresolved items. Preserve the original file and send nothing outside the project.

Check that the plan creates one new file and leaves the budget unconfirmed. Ask for revisions if it would change the original. To try search before running anything, follow the next section and return to the latest plan.

- **Windows** — Find **Review plan** at the top of the conversation. Scroll inside it to read a long plan. After **Hide**, use **Review plan** to reopen it. Check the project and revision, then choose **Confirm and run**. If the card says **Confirmed, not started**, check the details before choosing **Retry start**. Create a new plan if the project changed. After an interruption, check the original run and files first.
- **Linux** — Find the plan marked **Awaiting confirmation** at the top of the conversation. Expand **Plan details**. If you close the card, choose **Review Plan** to reopen it without starting a run. Choose **Confirm and execute plan**. A separate execution record opens in the same window. **Back to plan** returns to your original conversation and draft. **View execution** reopens the same run. After a disconnect, check the original plan before trying again.

Local confirmation applies to that revision. Unsent additions in the composer stay in the draft. Review file paths and commands if a separate approval appears. Once execution finishes, open `handoff.md` and check that `brief.txt` still contains the original two lines.

**Return to a running task.** From another regular conversation, Task center, Space or Creative, select the task status in the top bar. If several tasks are running in the background on Linux, select the number and choose by project and title. Your regular conversation keeps its draft and attachments. Returning to a task leaves any question or approval request open for you to handle.

**Check where the handoff went.** In the conversation running the task, open **Task Inspector → Progress** at the top right to see whether this turn needs your input. Progress also works in personal conversations. In a narrow window, choose **Back** to return to your draft and selection.

After the write completes, find `handoff.md` under **Task Inspector → Changes**. Only recorded, successful writes appear here. If someone changed the file later, Windows labels the preview as the current content. Linux previews text only when it matches the recorded version for this turn. Reopen it in **Files** to see later edits. If you declined a write, an older file with the same name may still exist.

## 4. Find the sentence again

In a long conversation, choose **Load Earlier Messages** at the top. Use **Latest message** to return to the current reply. Browsing earlier pages does not resend those messages to the model.

To copy a snippet on Windows, select the copy icon in the upper-right corner of the code block. On Linux, open **More** on the message. If it contains several blocks, select one by number and language, then choose **Copy code**.

Press **Ctrl+F** in the conversation and search for “Pine Grove”. On Windows, **F3** and **Shift+F3** step between matches. In Task center, Toolbox or the Canvas list, **Ctrl+F** focuses that page’s search. With focus in the Linux file pane, type `brief` to filter listed filenames. The pane does not search inside files.

Switch to a different regular task. Press **Ctrl+Shift+F** and search for “Pine Grove”. Check the project and task in the Windows sidebar or Linux **Find tasks**, then open the matching conversation. Verify that the original message contains the phrase. If you left it unsent, check the original draft instead.

Search for “Pine Grove” in **Task center**. If a message excerpt appears below a task title, check the project and open the result to jump to that message. To return to the same results, choose **Task center** in the Windows sidebar or the back arrow at the top left on Linux. Linux searches one page at a time. Use **Next** when available to check older conversations.

### Edit the prompt after a failure

If the latest turn in a local Agent or Chat session fails, check any files or partial replies it produced. Look above the composer for the editing action.

- **Windows** — Choose **Edit the Failed Run’s Prompt** to edit in the original conversation. This leaves the message unsent. **Retry** starts another run immediately.
- **Linux** — Choose **Edit in New Task**. The draft keeps the original project and mode. Personal tasks stay outside projects. The failed turn remains in history. New tasks share a text draft across projects, so check the project name before sending.

Neither action overwrites a draft. If the composer already holds unsent text or attachments, save anything you want to keep separately first. If the original task had attachments or the prompt is unavailable, enter the prompt yourself and select any files you still need. Review the message, then press **Ctrl+Enter** once.

### Save a draft for later

While writing a new task, choose **New task** or press **Ctrl+N** to keep the draft and start another task outside any project. The plus sign beside a project also saves the current draft, then starts a new task in that project. Selecting the project name brings the current text with you. Attachments stay in their original projects.

Open a new task in the original project, or outside any project for a personal draft. The clock in the top bar appears when there are drafts to recover. Choose **Recover Unsent Draft** and select a draft by time. If you already had another draft open, you can get it back from the same menu. Check the project and attachments before sending.

## 5. Verify a goal in a separate task

Create another local task in the same project. Choose **Goal** and use a different output file to keep the two exercises separate.

> Create review.md from brief.txt. Include only facts and open questions.

Enter one criterion per line. Use one to eight distinct items.

```text
review.md says the draft is due Friday and Lin Yue owns illustrations.
The budget is marked unconfirmed with no amount.
brief.txt is unchanged.
```

1. Choose **Start**. Read the verification result if available, then open both files and compare them yourself. A chat reply alone does not meet the first criterion.
2. If you pause, check what was written already. Editing the criteria leaves the goal paused. Choose **Continue** to start another cycle. Inspect partial results before continuing after an interruption.
3. In **Task center**, select **Review** on Windows or **Review needed** on Linux. When the goal needs review, choose **Review**. Tick only the items you verified. If the budget says zero, leave that criterion unchecked and request a correction. Choose **Confirm completion** once all criteria hold.

Confirm plans and review goals on the local computer. After a pause or interruption, inspect any files already created before deciding whether to continue.

## 6. Organize your conversations

Start a separate chat outside any project. Send “Reply with just the word Ready.” Wait for the reply, then leave a line in the draft. Open the conversation menu in the sidebar or Task center and choose **Move to Workspace…**. Check the parent folders if two projects have the same name. **Selecting a project moves the conversation immediately.** Open it in the project and check the messages and draft. To move it back, choose **Personal Task** from the same menu.

Files stay where they are. The next message uses the permissions of the new location. Running or archived tasks and conversations with attachments or file operations may be ineligible.

To restore one conversation, search in **Task center → Archived** and check the project. Clicking the title or excerpt leaves the conversation archived. Choose **Restore** on that row, then open the conversation under **Current**.

### Archive and restore multiple tasks on Windows

1. After the exercise, open **Task center**, choose the project and filter by keyword. Choose **Select** and tick two eligible practice tasks. **Select all** applies only to eligible rows in the current results. Running tasks cannot be selected. Changing the project, category or query clears the selection.
2. Choose **Archive**. Open **Archived**, select those rows again and choose **Restore**. Use **Done** or **Esc** to exit selection mode. If the batch did not go through, refresh the list and check each task’s state before selecting again.
3. End the exercise after restoring. Permanent bulk deletion is available only in **Archived** for eligible local conversations. Drafts, queued messages, goals and pending plans can prevent deletion. **Delete…** shows a count, titles and project paths. Compare paths for projects with the same name and cancel if unsure. Project files remain in place.

## 7. Device Link (Beta) and WebUI

To follow a task from another device, check pairing and access in **Settings → Devices Beta** on Windows or **Settings → Device Link · Beta** on Linux. Match the original computer, project and task before reviewing progress. Project files require separate access. After a disconnect, inspect the original computer first.

### Try a project task in the browser

Open the lower-left gear and choose **Settings → General → WebUI**. **Project and file permissions take effect as soon as the desktop accepts the change.** Check the updated switches, then start a new browser task. Existing desktop conversations stay private.

| Action | Windows | Linux |
| --- | --- | --- |
| Turn on WebUI | Each activation starts with independent chat only | Previously granted project and file access persists. Check **Shared projects** first |
| Share a project | With WebUI on, tick a registered project under **Projects** | Switch it on under **Shared projects**. You can do this with WebUI off |
| Allow file reads | Turn on **Files** for that project separately | Turn on **File access**. It appears only if the desktop project already has file access |
| Turn WebUI off and on again | Select the project again and re-enable any file access you need | Existing grants remain active. Switch off the project to withdraw sharing |

1. **Try text first.** Share only the practice project and leave file access off. For duplicate names, compare folder suffixes and match the number shown in the browser. Choose **Open in Browser**. If Linux requires pairing, get a one-time code from **Options → Pairing code** and enter it only in a trusted browser. Select the project, start a task and ask “Turn the Friday draft deadline into a one-line reminder.”
2. **Try a file.** Let the first task finish. Turn on file access for the project on the desktop. Check the switch, then start a new browser task. Ask “Read brief.txt in this project. Who owns the illustrations?” Use a path relative to the project root. Compare the answer with the original. The selected model may receive file contents, so use material you can share.
3. **Confirm on the computer.** Answer follow-up questions on the desktop. Every file write needs separate local approval. The browser cannot grant access, approve actions or run commands.

### Change access, withdraw sharing or disconnect

The browser shows only web tasks started under the current permissions. Changing file access or withdrawing sharing hides tasks from the previous grant. It does not recall content already retrieved or undo completed writes.

- **Windows** — Clearing a project checkbox or changing **Files** stops running web tasks under that project’s previous permissions. After a reload, choose **Open in Browser** on the desktop to reconnect.
- **Linux** — Earlier tasks can no longer use the previous grant. Their records remain on the computer. Check existing results before starting a new task under the updated permissions.

**Turning WebUI off** disconnects the browser. On both platforms, accepted tasks can continue running. To stop work, stop the task separately and check its status.
