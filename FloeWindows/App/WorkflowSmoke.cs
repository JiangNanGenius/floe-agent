// SPDX-License-Identifier: MPL-2.0
using Avalonia.VisualTree;
using System.Text.Json.Nodes;
using Avalonia.Automation;
using Avalonia.Input;
using Avalonia.Interactivity;
using Avalonia.LogicalTree;

namespace Floe.Windows;

internal sealed partial class Workbench
{
    private string? smokeCopiedText;
    private TaskCompletionSource? browserBlocked, browserCancelled;

    private async Task<TaskBrowserReader.Page> ReadBrowserFixture(string value, CancellationToken token)
    {
#if DEBUG
        if (Program.Smoke && messageLinkFixture != null) return await messageLinkFixture(value,token);
#endif
        if (!Program.Smoke || value != "https://example.invalid/reference") throw new InvalidDataException();
        if (browserBlocked != null)
        {
            browserBlocked.TrySetResult();
            try { await Task.Delay(Timeout.Infinite, token); }
            finally { if (token.IsCancellationRequested) browserCancelled?.TrySetResult(); }
        }
        return TaskBrowserReader.Parse("status=200 finalURL=https://example.invalid/reference?edition=2 contentType=text/html bytes=68 format=html startCharacter=0 nextOffset=none\n<title>Studio</title><p>First section. Second section.</p>", token);
    }

    private async Task CheckWorkflow(int port, Action<string, Window?> capture)
    {
        if (!Program.Smoke || app.Link != null || app.Active != null) throw new InvalidOperationException();
        prefs.Chinese = true; prefs.Notifications = false; prefs.Theme = "Light";
        Program.ApplyTheme(prefs);
        var model = new ModelProfile("fixture", "Studio", $"http://127.0.0.1:{port}/v1", "fixture", "chat");
        prefs.Models.Add(model); prefs.Selected = model.Id;
        string root = Directory.CreateDirectory(Path.Combine(db.DirectoryPath, "Studio")).FullName;
        var other = db.New("B", "", "chat");
        Select(null, root);
        var log = new List<string>();
        void Require(bool valid, string name)
        {
            if (!valid) throw new InvalidDataException(name);
            log.Add("PASS " + name);
        }
        async Task Wait(string phase, Func<bool> condition)
        {
            for (var i = 0; !condition(); i++)
            {
                if (i == 400) throw new TimeoutException(phase);
                await Task.Delay(25);
            }
            await Dispatcher.UIThread.InvokeAsync(() => { }, DispatcherPriority.Background);
        }
        async Task Pointer(Button button)
        {
            await Task.Delay(150);
            if (!button.IsEffectivelyVisible || !button.IsEnabled) throw new InvalidOperationException("Inactive action");
            var window = (Window)TopLevel.GetTopLevel(button)!;
            var center = button.TranslatePoint(new Rect(button.Bounds.Size).Center, window)!.Value;
            var hit = window.InputHitTest(center);
            if (hit != button && (hit as Control)?.FindLogicalAncestorOfType<Button>() != button &&
                button.GetVisualDescendants().All(x => x != hit)) throw new InvalidDataException("Hit test missed " + AutomationProperties.GetName(button));
            var pointer = new Pointer(Avalonia.Input.Pointer.GetNextFreeId(), PointerType.Mouse, true);
            button.RaiseEvent(new PointerPressedEventArgs(button, pointer, window, center, 1,
                new PointerPointProperties(RawInputModifiers.LeftMouseButton, PointerUpdateKind.LeftButtonPressed), KeyModifiers.None));
            button.RaiseEvent(new PointerReleasedEventArgs(button, pointer, window, center, 2,
                new PointerPointProperties(RawInputModifiers.None, PointerUpdateKind.LeftButtonReleased), KeyModifiers.None, MouseButton.Left));
            pointer.Dispose();
        }
        void KeyPress(KeyModifiers modifiers) => input.RaiseEvent(new KeyEventArgs
            { RoutedEvent = KeyDownEvent, Key = Key.Enter, KeyModifiers = modifiers });
        string FileIn(string name) => Path.Combine(root, name);
        File.WriteAllText(FileIn("keep.txt"), "attachment-snapshot");
        File.WriteAllText(FileIn("remove.txt"), "must-not-appear");
        await Task.Delay(300);
        input.Text = "Draft";
        input.CaretIndex = input.Text.Length;
        input.Focus();
        KeyPress(KeyModifiers.None);
        await Task.Delay(100);
        Require(input.Text!.IndexOfAny(new[] { (char)10, (char)13 }) >= 0 && app.Active == null, "Enter inserts newline without starting a task");
        input.Text = "first";
        Button Named(Control control, string label) => control.GetLogicalDescendants().OfType<Button>()
            .First(b => AutomationProperties.GetName(b) == label || b.Content as string == label);
        await ChooseInspectorAction("files");
        await Wait("workspace opened", () => workspaceBrowser != null);
        var browser = workspaceBrowser!;
        var list = browser.GetLogicalDescendants().OfType<ListBox>().Single();
        await Wait("workspace listing", () => list.Items.Contains("keep.txt"));
        list.SelectedIndex = list.Items.IndexOf("keep.txt");
        await Wait("preview", () => browser.GetLogicalDescendants().OfType<Button>().Any(b => AutomationProperties.GetAutomationId(b) == "workspace.attach"));
        capture("workspace", this);
        await Pointer(browser.GetLogicalDescendants().OfType<Button>().Single(b => AutomationProperties.GetAutomationId(b) == "workspace.attach"));
        await Wait("workspace closed", () => workspaceBrowser == null);
        Require(workspaceAttachments.Count == 1 && attachments.Single() == FileIn("keep.txt"), "main window preview attaches inspected bytes");
        File.WriteAllText(FileIn("keep.txt"), "replaced");
        bool stale = false;
        try { await Submit(); } catch (IOException) { stale = true; }
        Require(stale && app.Active == null && input.Text == "first" && attachments.Count == 1, "changed file refused before admission");
        File.WriteAllText(FileIn("keep.txt"), "attachment-snapshot");
        AttachFiles([FileIn("remove.txt")]);
        await Pointer(files.GetLogicalDescendants().OfType<Button>().Last());
        Require(attachments.SequenceEqual(new[]{FileIn("keep.txt")}) && input.IsFocused, "mouse removes one attachment and restores focus");
        mode = "chat";
        Select(other, other.Root);
        input.Text = "Draft in B";
        Select(null, root);
        Require(mode == "chat" && input.Text == "first" && attachments.Count == 1, "draft, mode and attachment follow conversation");
        await Task.Delay(250);
        Require(!compose.GetLogicalDescendants().OfType<Button>().Any(b =>
            AutomationProperties.GetName(b) == "Studio" && b.IsEffectivelyVisible && b.Flyout == null), "chat hides project controls");
        capture("attachments", this);
        Require(FlushDraft() && db.ReadDrafts().Any(d => d.Slot == ComposerDraft.Home && d.Text == "first"), "save before admission");
        KeyPress(KeyModifiers.Control);
        await Wait("admit first", () => ViewingRun && File.Exists(FileIn("first-ready")));
        var a = selected!;
        Require(!db.ReadDrafts().Any(d => d.Slot == ComposerDraft.Home && d.Text.Length > 0), "first admission consumes home draft");
        Require(workspaceAttachments.Count == 0, "admission clears old workspace version binding");
        var shownMessage = db.DisplayHistory(a.Id).Single().Content;
        Require(shownMessage.Contains("keep.txt") && !shownMessage.Contains("attachment-snapshot") &&
            db.History(a.Id).Single().Content.Contains("attachment-snapshot"), "verified attachment names only in the bubble");
        Require(QueueMode && stopRun.IsVisible && !app.Stopping && !preparing, "Ctrl Enter sends and releases composer");
        void Policy(string label) => ((MenuFlyout)delivery.Flyout!).Items.OfType<MenuItem>().Single(i => (string?)i.Header == label)
            .RaiseEvent(new RoutedEventArgs(MenuItem.ClickEvent));
        Policy("立即追加");
        Require(!QueueMode && db.InputPolicies()[a.Id] == false, "conversation overrides the queue default");
        Policy("跟随通用设置");
        Require(QueueMode && !db.InputPolicies().ContainsKey(a.Id), "conversation returns to general preference");
        input.Text = "queued";
        Require(FlushDraft() && db.ReadDrafts().Any(d => d.Slot == a.Id && d.Text == "queued"), "draft saved during run");
        await Pointer(send);
        await Wait("queued", () => db.Waiting(a.Id).Count == 1);
        Require(!db.ReadDrafts().Any(d => d.Slot == a.Id), "enqueue consumes exactly its draft");
        Require(input.Text == "" && !app.Stopping && db.History(a.Id).Count == 1, "queue does not stop or prematurely append");
        async Task<(Window Window,TextBox Editor)> EditQueue()
        {
            var button = Named(queuePanel, "消息操作");
            await Pointer(button);
            var menu = (MenuFlyout)button.Flyout!;
            await Wait("message menu", () => menu.IsOpen);
            var item = menu.Items.OfType<MenuItem>().Single(i => (string?)i.Header == "编辑");
            menu.Hide();
            item.RaiseEvent(new RoutedEventArgs(MenuItem.ClickEvent));
            await Wait("message editor", () => OwnedWindows.Any(w => w.Title == "编辑消息"));
            var window = OwnedWindows.Single(w => w.Title == "编辑消息");
            var editor = window.GetLogicalDescendants().OfType<TextBox>().Single();
            await Wait("message focus", () => editor.IsFocused);
            return (window,editor);
        }
        var editing = await EditQueue();
        var preedit = editing.Editor.GetVisualDescendants().OfType<Avalonia.Controls.Presenters.TextPresenter>().First();
        editing.Editor.Text = "partial";
        preedit.PreeditText = "cao";
        try
        {
            foreach (var key in new[] { Key.Enter, Key.Escape })
            {
                editing.Editor.RaiseEvent(new KeyEventArgs { RoutedEvent = KeyDownEvent, Key = key,
                    KeyModifiers = key == Key.Enter ? KeyModifiers.Control : KeyModifiers.None });
                Require(editing.Window.IsVisible && editingQueue != null && editing.Editor.Text == "partial" &&
                    db.WaitingMessage(db.Waiting(a.Id).Single())?.Content == "queued",
                    "queue edit remains open without saving during composition");
            }
        }
        finally { preedit.PreeditText = ""; }
        editing.Editor.Text = "queued";
        editing.Editor.CaretIndex = editing.Editor.Text!.Length;
        editing.Editor.RaiseEvent(new KeyEventArgs { RoutedEvent = KeyDownEvent, Key = Key.Enter });
        Require(editing.Window.IsVisible && editing.Editor.Text.IndexOfAny(['\r','\n']) >= 0, "queue Enter inserts newline instead of saving");
        editing.Editor.Text = "queued\nsecond line";
        await Task.Delay(180);
        capture("queue-edit", editing.Window);
        editing.Editor.RaiseEvent(new KeyEventArgs { RoutedEvent = KeyDownEvent, Key = Key.Enter, KeyModifiers=KeyModifiers.Control });
        await Wait("queue saved", () => editingQueue == null && !editing.Window.IsVisible);
        Require(db.WaitingMessage(db.Waiting(a.Id).Single())!.Content.ReplaceLineEndings("\n") == "queued\nsecond line" &&
            db.History(a.Id).Count == 1, "queue edit preserves multiline content without early delivery");
        input.Text = "remove this";
        KeyPress(KeyModifiers.Control);
        await Wait("queue 2", () => db.Waiting(a.Id).Count == 2);
        var actions = queuePanel.GetLogicalDescendants().OfType<Button>().Where(b => b.Flyout != null).ToArray();
        ((MenuItem)((MenuFlyout)actions.Last().Flyout!).Items[1]!).RaiseEvent(new RoutedEventArgs(MenuItem.ClickEvent));
        Require(db.Waiting(a.Id).First().Preview == "remove this", "move pending message to front");
        await Pointer(queuePanel.GetLogicalDescendants().OfType<Button>().First(b =>
            AutomationProperties.GetName(b) == "移除 remove this"));
        Require(db.Waiting(a.Id).Count == 1, "remove one queued item");
        input.Text = "draft while busy";
        await Task.Delay(200);
        capture("queued", this);
        var staleStop = stopRun;
        var staleSend = send;
        Select(other, other.Root);
        Require(db.ReadDrafts().Any(d => d.Slot == a.Id && d.Text == "draft while busy"), "new text durable while queue runs");
        staleSend.RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
        staleStop.RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
        Require(input.Text == "Draft in B" && !app.Stopping && db.Waiting(a.Id).Count == 1, "stale buttons cannot control a different task");
        File.WriteAllText(FileIn("release"), "");
        await Wait("background queue", () => app.Active == null && db.RunAnswer(db.Threads().Single(t => t.Id == a.Id)) == "queued result");
        Require(selected?.Id == other.Id && input.Text == "Draft in B" && db.Waiting(a.Id).Count == 0, "background queue drains only into original task");
        Select(db.Threads().Single(t => t.Id == a.Id), root);
        Require(input.Text == "draft while busy", "background completion preserves unsent draft");
        input.Text = "steer-start";
        await Pointer(send);
        await Wait("steer ready", () => File.Exists(FileIn("steer-ready")));
        input.Text = "change direction";
        await Pointer(send);
        await Wait("steer row", () => db.Waiting(a.Id).Count == 1);
        await Pointer(queuePanel.GetLogicalDescendants().OfType<Button>().First());
        await Wait("promoted", () => app.Active == null);
        Require(db.RunAnswer(selected!)?.EndsWith("steered result") == true && db.Waiting(a.Id).Count == 0, "promote queued text into the current model turn");
        input.Text = "stop-start";
        await Pointer(send);
        await Wait("stop ready", () => File.Exists(FileIn("stop-ready")));
        input.Text = "after cancellation";
        await Pointer(send);
        await Pointer(stopRun);
        await Wait("stopped", () => app.Active == null);
        var cancelledEdit = await EditQueue();
        cancelledEdit.Editor.Text = "not committed";
        cancelledEdit.Editor.RaiseEvent(new KeyEventArgs { RoutedEvent = KeyDownEvent, Key = Key.Escape });
        await Wait("cancel edit", () => editingQueue == null && !cancelledEdit.Window.IsVisible);
        Require(db.WaitingMessage(db.Waiting(a.Id).Single())?.Content == "after cancellation", "Esc does not alter stored queue");
        var retryEdit = await EditQueue();
        retryEdit.Editor.Text = "   ";
        await Pointer(Named(retryEdit.Window, "保存"));
        Require(retryEdit.Window.IsVisible && db.WaitingMessage(db.Waiting(a.Id).Single())?.Content == "after cancellation",
            "blank edit cannot erase pending input");
        retryEdit.Editor.Text = "after cancellation";
        await Pointer(Named(retryEdit.Window, "保存"));
        await Wait("retry edit", () => editingQueue == null);
        Require(selected?.Outcome == "cancelled" && db.Waiting(a.Id).Count == 1, "stop leaves next message unsent");
        await Task.Delay(200);
        capture("stopped-queue", this);
        input.Text = "Unsaved";
        input.SelectionStart = 5;
        input.SelectionEnd = 1;
        MenuFlyout FirstActions() => (MenuFlyout)transcript.GetLogicalDescendants().OfType<Button>().First(b => b.Flyout is MenuFlyout).Flyout!;
        var reuse = (MenuItem)FirstActions().Items[1]!;
        reuse.RaiseEvent(new RoutedEventArgs(MenuItem.ClickEvent));
        Require(input.Text == "Unsaved\n\nfirst" && attachments.Count == 0, "reuse visible prompt without embedded file name or bytes");
        Require(input.SelectionStart == 5 && input.SelectionEnd == 1, "message reuse preserves backward draft selection");
        async Task<(MenuItem Copy, MenuItem Append)> OpenMessage(SelectableTextBlock message)
        {
            message.BringIntoView();
            await Task.Delay(140);
            message.RaiseEvent(new ContextRequestedEventArgs { RoutedEvent = Control.ContextRequestedEvent });
            var menu = message.ContextMenu!;
            await Wait("message context menu", () => menu.IsOpen);
            return ((MenuItem)menu.Items[0]!, (MenuItem)menu.Items[1]!);
        }
        void ClickMessage(SelectableTextBlock message, MenuItem item)
        {
            if (!item.IsEnabled) throw new InvalidOperationException("Inactive message action");
            item.RaiseEvent(new RoutedEventArgs(MenuItem.ClickEvent));
            message.ContextMenu!.Close();
        }
        var firstBubble = mounted.Values.Single(row => row.GetLogicalDescendants().OfType<Button>()
            .Any(b => AutomationProperties.GetName(b) == "预览附件 · keep.txt"));
        var labels = firstBubble.GetLogicalDescendants().OfType<SelectableTextBlock>().ToArray();
        var attachmentLabel = labels.Single(t => t.Text?.Contains("keep.txt") == true);
        var originalMessage = labels.Single(t => t.Text == "first");
        Require(attachmentLabel.ContextMenu == null && originalMessage.ContextMenu != null,
            "message actions belong to the prompt, not its attachment control");
        var initialMenu = await OpenMessage(originalMessage);
        ClickMessage(originalMessage, initialMenu.Copy);
        Require(smokeCopiedText == "first", "copy visible prompt only without attachment name or content");
        originalMessage.SelectionStart = 1; originalMessage.SelectionEnd = 4;
        input.SelectionStart = input.SelectionEnd = 3;
        var rangeMenu = await OpenMessage(originalMessage);
        Require(rangeMenu.Copy.Header is "复制选区" && rangeMenu.Append.IsEnabled, "selection menu offers copy and append");
        ClickMessage(originalMessage, rangeMenu.Append);
        Require(input.Text == "Unsaved\n\nfirst\n\nirs" && attachments.Count == 0 && app.Active == null &&
            db.Waiting(a.Id).Count == 1, "append only selection, no send or queue operation");
        Require(input.SelectionStart == 3 && input.SelectionEnd == 3, "message selection preserves a middle caret");
        input.Text = "Unsaved\n\nfirst";
        db.Append(other.Id, new("user", "legacy\n\n--- doc.txt ---\ncontents"));
        db.Append(other.Id, new("user", "Local ⟨credential:00000000-0000-0000-0000-000000000000⟩"));
        db.Append(other.Id, new("assistant", "**Shown** text\nnext line\n\n~~~txt\none\n  two ⟨credential:00000000-0000-0000-0000-000000000000⟩\n~~~\n\n[unused]: https://example.invalid/hidden"));
        Select(other, "");
        smokeCopiedText = null;
        rangeMenu.Copy.RaiseEvent(new RoutedEventArgs(MenuItem.ClickEvent));
        rangeMenu.Append.RaiseEvent(new RoutedEventArgs(MenuItem.ClickEvent));
        Require(smokeCopiedText == null && input.Text == "Draft in B", "stale menu cannot copy or modify a different task");
        reuse.RaiseEvent(new RoutedEventArgs(MenuItem.ClickEvent));
        Require(input.Text == "Draft in B" && FirstActions().Items.Count == 1, "stale reuse ignored and legacy file requires text selection");
        var legacyText = transcript.GetLogicalDescendants().OfType<SelectableTextBlock>().First(t => t.Text?.StartsWith("legacy") == true);
        var legacyMenu = await OpenMessage(legacyText);
        Require(!legacyMenu.Append.IsEnabled, "no whole message reuse for legacy files");
        legacyText.ContextMenu!.Close();
        ((MenuItem)FirstActions().Items[0]!).RaiseEvent(new RoutedEventArgs(MenuItem.ClickEvent));
        await Wait("select text", () => OwnedWindows.Any(w => w.Title == "选择文本"));
        var selectionWindow = OwnedWindows.Single(w => w.Title == "选择文本");
        var selectedMessage = selectionWindow.GetLogicalDescendants().OfType<TextBox>().Single();
        var useText = Named(selectionWindow, "添加到草稿");
        Require(!useText.IsEnabled, "select all cannot bypass legacy file protection");
        selectedMessage.SelectionStart = 0; selectedMessage.SelectionEnd = 6;
        await Task.Delay(150);
        capture("message-selection", selectionWindow);
        await Pointer(useText);
        await Wait("append selected", () => OwnedWindows.Count == 0);
        Require(input.Text == "Draft in B\n\nlegacy" && attachments.Count == 0 && app.Active == null,
            "only explicit fragment from legacy message appended");
        input.Text = "Draft in B";
        var protectedMessage = transcript.GetLogicalDescendants().OfType<SelectableTextBlock>().Single(t => t.Text == "Local [凭据]");
        var protectedMenu = await OpenMessage(protectedMessage);
        ClickMessage(protectedMessage, protectedMenu.Copy);
        Require(smokeCopiedText == "Local [凭据]", "credential references stay masked in context copy");
        var copyCode = Named(transcript, "复制代码");
        copyCode.BringIntoView();
        await Pointer(copyCode);
        var codeProjection = smokeCopiedText;
        Require(codeProjection?.TrimEnd('\r','\n') == "one\n  two [凭据]", "code copy preserves indentation and line breaks while hiding credential ID");
        var copyReply = transcript.GetLogicalDescendants().OfType<Button>().Last(b => AutomationProperties.GetName(b) == "复制整条消息");
        copyReply.BringIntoView();
        await Pointer(copyReply);
        Require(smokeCopiedText == "Shown text\nnext line\n\n" + codeProjection, "copy reply preserves code but excludes formatting and hidden link definitions");
        var answerActions = (MenuFlyout)transcript.GetLogicalDescendants().OfType<Button>().Last(b => b.Flyout is MenuFlyout).Flyout!;
        ((MenuItem)answerActions.Items[0]!).RaiseEvent(new RoutedEventArgs(MenuItem.ClickEvent));
        await Wait("view reply", () => OwnedWindows.Any(w => w.Title == "选择文本"));
        var replyWindow = OwnedWindows.Single(w => w.Title == "选择文本");
        var visibleReply = replyWindow.GetLogicalDescendants().OfType<TextBox>().Single();
        Require(visibleReply.Text == smokeCopiedText, "expanded text uses the same visible reply as copy");
        await Task.Delay(160);
        capture("message-projection",replyWindow);
        await Pointer(Named(replyWindow, "完成"));
        await Wait("close reply",()=>OwnedWindows.Count==0);
        await Pointer(Named(projects, "收起 Studio"));
        Require(selected?.Id == other.Id && input.Text == "Draft in B" && folded.Contains(root), "disclosure changes only expansion");
        await Pointer(Named(projects, "Studio"));
        Require(selected == null && project == root && db.RestoreSelection() == (null, root) && !folded.Contains(root),
            "project name opens empty task without inserting history");
        input.Text = "Project draft";
        input.SelectionStart = 0; input.SelectionEnd = 7;
        await AddPickedFiles([FileIn("keep.txt")]);
        await Pointer(newTask);
        Require(project == "" && input.Text == "" && attachments.Count == 0 && recoverDraft == null &&
            db.RestoreSelection() == (null, ""), "explicit new task separates the previous project draft");
        input.Text = "Adjusted draft";
        Width = MinWidth; Height = MinHeight;
        await Task.Delay(300);
        capture("project-narrow", this);
        await Pointer(Named(projects, "新建任务 · Studio"));
        Require(project == root && selected == null && OwnedWindows.Count == 0, "project plus targets the named folder without a picker");
        Width = 1180; Height = 800;
        await Task.Delay(260);
        Require(input.Text == "" && attachments.Count == 0 && recoverDraft != null, "project plus leaves personal draft in its own scope");
        await Pointer(recoverDraft!);
        var choicesMenu = (MenuFlyout)recoverDraft!.Flyout!;
        await Wait("recover menu", () => choicesMenu.IsOpen);
        var recover = choicesMenu.Items.OfType<MenuItem>().First();
        choicesMenu.Hide();
        recover.RaiseEvent(new RoutedEventArgs(MenuItem.ClickEvent));
        await Wait("recover project", () => input.Text == "Project draft");
        Require(input.SelectedText == "Project" && attachments.Single() == FileIn("keep.txt"), "restore scoped text, selection and original attachment");
        await Pointer(files.GetLogicalDescendants().OfType<Button>().Single());
        await Task.Delay(180);
        var row = Named(projects, a.Title);
        ((MenuItem)row.ContextMenu!.Items[0]!).RaiseEvent(new RoutedEventArgs(MenuItem.ClickEvent));
        Require(db.HistoryFlags()[a.Id] == "pinned", "pin persists");
        await Task.Delay(180);
        row = Named(projects, a.Title);
        ((MenuItem)row.ContextMenu!.Items[1]!).RaiseEvent(new RoutedEventArgs(MenuItem.ClickEvent));
        Require(db.HistoryFlags()[a.Id] == "archived", "archive keeps history");
        await Pointer(remoteFilter);
        await Pointer(Named(centerFilters, "已归档"));
        await Task.Delay(250);
        capture("archive", this);
        await Pointer(Named(centerRows, "恢复 " + a.Title));
        Require(inCenter && centerPage == CenterPage.Archived && selected == null && input.Text == "Project draft" &&
            db.Waiting(a.Id).Count == 1 && db.HistoryFlags().Count == 0, "restore preserves the current page, draft and unsent queue");
        await Pointer(Named(centerFilters, "需核对"));
        await Task.Delay(220);
        capture("task-center", this);
        await Pointer(Named(centerRows, a.Title));
        Require(selected?.Id == a.Id && input.Text == "Unsaved\n\nfirst" && db.Waiting(a.Id).Count == 1,
            "explicit open restores the original draft and unsent queue");
        await Task.Delay(220);
        capture("grouped", this);
        var settingsButton = this.GetLogicalDescendants().OfType<Button>().Single(b => AutomationProperties.GetAutomationId(b) == "sidebar.settings");
        await Pointer(settingsButton);
        await Wait("settings", () => OwnedWindows.Count == 1);
        var settingsWindow = OwnedWindows.Single();
        void Esc() => settingsWindow.RaiseEvent(new KeyEventArgs { RoutedEvent = KeyDownEvent, Key = Key.Escape });
        OpenSettingsCategory(settingsWindow, "模型供应商");
        await Pointer(Named(settingsWindow, "添加模型"));
        TextBox[] Fields() => ModelEditorFields(settingsWindow);
        var count = prefs.Models.Count;
        Fields()[0].Text = "cancelled";
        Esc();
        Require(settingsWindow.IsVisible && prefs.Models.Count == count, "Esc cancels model edit and returns to list");
        await Pointer(Named(settingsWindow, "添加模型"));
        Fields()[0].Text = "Studio draft";
        Fields()[1].Text = model.BaseUrl;
        Fields()[2].Text = "second";
        await Pointer(Named(settingsWindow, "保存"));
        Require(settingsWindow.IsVisible && prefs.Models.Count == count + 1 && db.Load().Selected == model.Id, "save only new profile and preserve default");
        Esc();
        if (settingsWindow.IsVisible && settingsWindow.ClientSize.Width<740)
            await Pointer((Button)SettingsTarget(settingsWindow,"done")!);
        await Wait("return to task", () => OwnedWindows.Count == 0 && input.IsFocused);
        Require(input.Text == "Unsaved\n\nfirst" && selected?.Id == a.Id, "settings return to same conversation with draft and focus");
        foreach (var (status, next, partial) in new[] { (200, "none", false), (200, "200000", true),
                     (206, "none", true), (206, "200000", true) })
        {
            var page = TaskBrowserReader.Parse($"status={status} finalURL=https://example.invalid/ contentType=text/html bytes=26 format=html startCharacter=0 nextOffset={next}\nstatus=206 nextOffset=none", CancellationToken.None);
            Require(page.Partial == partial, $"browser response {status} cursor {next}");
        }
        async Task<Grid> ReadFixture()
        {
            var browse = ((MenuFlyout)more.Flyout!).Items.OfType<MenuItem>().Single(i => i.Header is "浏览网页");
            browse.RaiseEvent(new RoutedEventArgs(MenuItem.ClickEvent));
            await Wait("browser", () => taskBrowser != null);
            var win = taskBrowser!;
            win.GetLogicalDescendants().OfType<TextBox>().First(x => !x.IsReadOnly).Text = "https://example.invalid/reference";
            await Pointer(Named(win, "前往"));
            return win;
        }
        var web = await ReadFixture();
        await Wait("page text", () => web.GetLogicalDescendants().OfType<TextBox>().Any(x => x.IsReadOnly));
        var article = web.GetLogicalDescendants().OfType<TextBox>().Single(x => x.IsReadOnly);
        article.SelectionStart = article.Text!.IndexOf("Second", StringComparison.Ordinal);
        article.SelectionEnd = article.SelectionStart + 6;
        await Task.Delay(130);
        capture("browser", this);
        await Pointer(Named(web, "引用选文"));
        await Wait("quote", () => taskBrowser == null);
        Require(input.Text == "Unsaved\n\nfirst\n\n> Second\n来源 · https://example.invalid/reference" && app.Active == null,
            "selected excerpt and source added to original draft only");
        async Task BeginRead()
        {
            browserBlocked = new(TaskCreationOptions.RunContinuationsAsynchronously);
            browserCancelled = new(TaskCreationOptions.RunContinuationsAsynchronously);
            await ReadFixture();
            await Wait("browser blocked", () => browserBlocked.Task.IsCompleted);
        }
        await BeginRead();
        CloseTaskBrowser();
        await Wait("browser close cancelled", () => browserCancelled!.Task.IsCompleted);
        await BeginRead();
        Select(other, "");
        await Wait("browser switch cancelled", () => browserCancelled!.Task.IsCompleted);
        Require(taskBrowser == null && input.Text == "Draft in B", "close or task switch cancels outstanding read without stale callbacks");
        await Pointer(newTask);
        input.Text = "choices";
        mode = "chat";
        await Pointer(send);
        await Wait("choice 1", () => displayed?.Card?.Index == 1);
        var activeQuestion = selected!;
        var q = displayed!;
        await Pointer(Named(review, "PDF"));
        await Pointer(Named(review, "Text"));
        Require(!q.Answer.Task.IsCompleted && q.Card!.Selection.SetEquals(["b"]), "single choice replaces without submitting");
        var invalid = new JsonObject
        {
            ["operation"] = "answerQuestion",
            ["target"] = new JsonObject { ["conversationID"] = activeQuestion.Id, ["runID"] = activeQuestion.Run,
                ["requestID"] = q.Id, ["questionID"] = q.Id, ["expectedRevision"] = 1 }
        };
        async Task<bool> Rejected(string[] ids, string? custom = null)
        {
            invalid["operationID"] = Store.Uuid();
            invalid["answer"] = new JsonObject { ["selectedOptionIDs"] = new JsonArray(ids.Select(x => (JsonNode)JsonValue.Create(x)!).ToArray()), ["customText"] = custom };
            var result = await app.HandleRemote("fixture", invalid);
            return (bool?)result["question"]?["accepted"] == false;
        }
        var detail = await app.HandleRemote("fixture", new JsonObject { ["operation"] = "taskDetail", ["conversationID"] = activeQuestion.Id });
        var card = detail["detail"]?["pendingQuestion"]?["questions"]?[0];
        Require(card?["options"]?.AsArray().Count == 2 && (string?)card?["options"]?[0]?["label"] == "PDF" &&
            (string?)card["selectionMode"] == "single" && await Rejected(["a","a"]) && await Rejected(["c"]) &&
            await Rejected(["a","b"]) && await Rejected(["a"], "other") && !q.Answer.Task.IsCompleted,
            "device card and invalid IDs, duplicates, exclusivity");
        var staleNext = Named(review, "下一步");
        Select(other, "");
        staleNext.RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
        Require(input.Text == "Draft in B" && !q.Answer.Task.IsCompleted, "stale selection cannot settle another task");
        Select(activeQuestion, activeQuestion.Root);
        await Task.Delay(220);
        capture("choice-single", this);
        await Pointer(Named(review, "下一步"));
        await Wait("choice 2", () => displayed?.Card?.Index == 2);
        Require(await Rejected(["a"]) && !displayed!.Answer.Task.IsCompleted, "prior question cannot settle the next one");
        await Pointer(Named(review, "Summary"));
        await Pointer(Named(review, "Details"));
        await Pointer(Named(review, "Details，已选"));
        await Pointer(Named(review, "Appendix"));
        var note = review.GetLogicalDescendants().OfType<TextBox>().Last();
        note.Text = "short";
        Require(note.Focus(), "note can receive focus");
        note.SelectionStart = 4;
        note.SelectionEnd = 1;
        await FindInConversation();
        var questionFind = this.GetLogicalDescendants().OfType<TextBox>().Single(t =>
            AutomationProperties.GetName(t) == T("会话内查找", "Find in conversation"));
        await Wait("find while answering", () => questionFind.IsFocused);
        questionFind.RaiseEvent(new KeyEventArgs { RoutedEvent = KeyDownEvent, Key = Key.Escape });
        await Wait("note after find", () => note.IsFocused);
        Require(note.SelectionStart == 4 && note.SelectionEnd == 1 && note.Text == "short",
            "closing find restores the note field and reverse selection");
        await ChooseInspectorAction("progress");
        await Wait("progress while answering", () => progressPane != null);
        await Pointer(progressPane!.GetLogicalDescendants().OfType<Button>().Single(b => b.IsEffectivelyVisible &&
            AutomationProperties.GetAutomationId(b) is "progress.back" or "progress.close"));
        await Wait("note after inspector", () => progressPane == null && note.IsFocused);
        Require(note.SelectionStart == 4 && note.SelectionEnd == 1 && displayed!.Card!.Custom == "" &&
            displayed.Card.Selection.SetEquals(["a","c"]) && !displayed.Answer.Task.IsCompleted,
            "returning from progress preserves the note and does not answer");
        Select(other, "");
        Select(activeQuestion, activeQuestion.Root);
        await Task.Delay(220);
        Require(displayed!.Card!.Selection.SetEquals(["a","c"]) && !displayed.Answer.Task.IsCompleted &&
            review.GetLogicalDescendants().OfType<TextBox>().Last().Text == "short", "multiple choices and note survive task switch");
        var restoredNote = review.GetLogicalDescendants().OfType<TextBox>().Last();
        Require(restoredNote != note && restoredNote.IsFocused && restoredNote.SelectionStart == 4 &&
            restoredNote.SelectionEnd == 1, "remounted question restores the active note and reverse selection");
        capture("choice-multiple", this);
        await Pointer(Named(review, "回答"));
        await Wait("question completion", () => app.Active == null);
        Require(db.RunAnswer(selected!) == "answers verified", "only final answers reach the model once");
        await Pointer(this.GetLogicalDescendants().OfType<Button>().Single(b => AutomationProperties.GetAutomationId(b) == "sidebar.settings"));
        await Wait("general preferences", () => OwnedWindows.Count == 1);
        var preferences = OwnedWindows.Single();
        if (preferences.ClientSize.Width<740) await Pointer((Button)SettingsTarget(preferences,"page.0")!);
        preferences.GetLogicalDescendants().OfType<ComboBox>().Single(b => AutomationProperties.GetName(b) == "运行中发送").SelectedIndex = 1;
        await Pointer(Named(preferences, "保存"));
        await Wait("saved preferences", () => OwnedWindows.Count == 0);
        Require(!db.Load().QueueByDefault && !prefs.QueueByDefault, "default delivery preference saves from General");
        StartSchedules();
        bool wasExecutor = prefs.Executor, wasBridge = prefs.Bridge;
        prefs.Bridge = prefs.Executor = true;
        var followRoot = Directory.CreateDirectory(Path.Combine(db.DirectoryPath, "Quotes")).FullName;
        File.WriteAllText(Path.Combine(followRoot, "offers.csv"), "项目,数量,单价\n支架,3,14\n卡扣,2,\n");
        var share = db.Grant("Studio", followRoot, true);
        string follow = Store.Uuid();
        var accepted = await app.DeviceTask(share.Peer, new()
        {
            ["version"] = 2, ["operation"] = "followStart", ["projectID"] = share.Project,
            ["grantID"] = share.Id, ["operationID"] = follow, ["folder"] = ".", ["kind"] = "quote"
        }, () => true);
        Require((string?)accepted["receipt"]?["planID"] == follow, "follow-up admitted without ordinary schedule");
        Hide();
        await app.PollFollowUps(Store.Now / 1000, id => id == share.Peer);
        Require(!IsVisible && app.Active == null && db.FollowUpHistory(follow).Single().Outcome == "draft",
            "hidden host checks local project without conversation or model");
        Reveal();
        await Task.Delay(300);
        await Pointer(remoteFilter);
        await Pointer(Named(centerActions, "定时任务"));
        await Wait("schedule dialog", () => scheduleListWindow != null);
        var plans = scheduleListWindow!;
        Require(plans.GetLogicalDescendants().OfType<TextBlock>().Count(b => b.Text == "项目跟进 Beta") == 1 &&
            !plans.Title!.Contains("Beta"), "only the cross-device follow-up group is marked Beta");
        var preview = plans.GetLogicalDescendants().OfType<Expander>().Single();
        preview.IsExpanded = true;
        await Task.Delay(450);
        var quote = plans.GetLogicalDescendants().OfType<SelectableTextBlock>().Single(t => t.Text?.Contains("支架") == true);
        Require(quote.IsEffectivelyVisible && quote.Text!.Contains("42") && quote.Text.Contains("待核对"),
            "schedule center shows known subtotal and missing price");
        capture("follow-up", plans);
        await Pointer(Named(plans, "停止跟进"));
        Require(db.FollowUps(follow).Single() is { State: "stopped", Next: null, Revision: 2 } &&
            db.ScheduleEntries().Count == 0, "local follow-up stop isolated from ordinary scheduler");
        await Task.Delay(300);
        capture("follow-up-stopped", plans);
        prefs.Bridge = wasBridge; prefs.Executor = wasExecutor;
        app.ForgetPermissions(share.Peer);
        Require(!plans.GetLogicalDescendants().OfType<Expander>().Any(), "revoked draft leaves open schedule view");
        await Pointer(Named(plans, "新建"));
        plans.GetLogicalDescendants().OfType<TextBox>().Single(b => AutomationProperties.GetName(b) == "任务内容").Text = "calendar";
        await Pointer(Named(plans, "保存"));
        var plan = db.ScheduleEntries().Single();
        Require(plan.Owner == selected?.Id && plan.State == "enabled" && db.ScheduleHistory(plan.Id, 1).Count == 0,
            "save schedule on original local conversation without starting it");
        await Pointer(Named(plans, "暂停"));
        Require(db.ScheduleEntries().Single().State == "paused", "pause from schedule center");
        await Pointer(Named(plans, "恢复"));
        Require(db.ScheduleEntries().Single().State == "enabled", "resume from schedule center");
        await Task.Delay(180);
        capture("schedules", plans);
        await Pointer(Named(plans, "立即运行"));
        await Wait("manual schedule", () => scheduleListWindow == null && app.Active == null && !scheduleStarting);
        var proof = db.ScheduleHistory(plan.Id, 5).Single();
        Require(proof.State == "completed" && db.RunAnswer(selected!) == "schedule completed" && proof.Run == selected!.Run,
            "manual schedule receipt and original task result agree");
        StopSchedules();
        StartSchedules();
        Require(db.ScheduleHistory(plan.Id, 5).Count == 1 && !scheduleStarting && scheduleClock.IsEnabled,
            "schedule restart does not replay manual slot");
        StopSchedules();
        Require(!scheduleClock.IsEnabled, "shutdown stops polling");
        await Pointer(newTask);
        input.Text = "delegate-review";
        await Pointer(send);
        await Wait("delegation", () => selected?.Outcome == "completed" && app.Active == null);
        Require(db.Delegations(selected!).Single() is { State: "ok", Answer: "child-only result" } && db.RunAnswer(selected!) == "combined result",
            "child success and parent completion backed by separate receipts");
        await Pointer(subagents);
        await Wait("child detail", () => delegationWindow != null);
        await Task.Delay(300);
        capture("subagents", delegationWindow!);
        await Pointer(Named(delegationWindow!, "完成"));
        await Wait("child close", () => delegationWindow == null);
        Select(other, "");
        Require(!subagents.IsVisible && input.Text == "Draft in B", "child detail bound to original conversation");
        await CheckTextNavigation(capture, Pointer, Require, Wait, Named, root, a.Id);
        await CheckTemporaryNavigation(capture, Pointer, Require, Wait, Named, root);
        await CheckOfficeNavigation(capture, Pointer, Require, Wait, Named);
        prefs.DefaultFilePolicy=FilePolicy.Model; db.Save(prefs);
        string checkedRoot = Directory.CreateDirectory(Path.Combine(db.DirectoryPath, "Reviewed")).FullName;
        Select(null, checkedRoot);
        Require(filePolicy is { IsVisible: true } && db.ReviewPolicy(null, checkedRoot) == FilePolicy.Model,
            "new local project starts with automatic changes");
        input.Text = "local-deny";
        input.SelectAll();
        var originalMenu = (MenuFlyout)filePolicy!.Flyout!;
        await Pointer(filePolicy);
        await Wait("file policy", () => originalMenu.IsOpen);
        capture("file-policy", this);
        var chooseAsk = originalMenu.Items.OfType<MenuItem>().Single(item=>item.Header is "询问");
        originalMenu.Hide();
        chooseAsk.RaiseEvent(new RoutedEventArgs(MenuItem.ClickEvent));
        await Wait("ask preference", () => db.FileReviewChoice(null, checkedRoot) == true);
        Require(input.Text == "local-deny" && input.SelectedText == "local-deny" && db.ReviewPolicy(null, root) == FilePolicy.Model,
            "stricter review preserves the draft and stays in this project");
        Width = 740;
        await Task.Delay(300);
        capture("local-ask-zh", this);
        await Pointer(send);
        await Wait("local approval", () => app.Pending?.LocalOnly == true);
        var task = app.Active!;
        var localPrompt = app.Pending!;
        Require(localPrompt.File?.Path == "local-deny.txt" && filePolicy is { IsEnabled: false } &&
            db.FileReviewChoice(task.Id, checkedRoot) == true && db.ReviewPolicy(null, checkedRoot) == FilePolicy.Model,
            "review follows admitted task only, locked while busy");
        var localDetail = await app.HandleRemote("fixture", new() { ["operation"]="taskDetail", ["conversationID"]=task.Id });
        var attempt = await app.HandleRemote("fixture", new() {
            ["operation"]="resolveApproval", ["operationID"]=Store.Uuid(), ["conversationID"]=task.Id,
            ["runID"]=task.Run, ["callID"]=localPrompt.Id, ["decision"]=new JsonObject { ["allow"]=true }
        });
        Require(localDetail["detail"]?["pendingApproval"] == null && (string?)attempt["approval"]?["resolution"] == "notPending" &&
            !localPrompt.Answer.Task.IsCompleted, "remote cannot read or approve local file prompt");
        await Task.Delay(180);
        capture("local-review", this);
        var priorApproval = Named(review, "仅允许一次");
        await Pointer(Named(review, "拒绝"));
        await Wait("declined", () => app.Active == null);
        Require(!File.Exists(Path.Combine(checkedRoot, "local-deny.txt")), "decline leaves project intact");
        Require(db.DisplayHistory(task.Id).Any(m => m.Role == "activity" && m.Content == "创建文件 · 已拒绝") &&
            transcript.GetLogicalDescendants().OfType<SelectableTextBlock>().Any(t => t.Text == "↳  创建文件 · 已拒绝"),
            "declined file operation has a readable localized activity in history and on screen");
        prefs.Chinese = false;
        LayoutApp();
        await Task.Delay(300);
        Require(filePolicy?.IsEnabled == true && AutomationProperties.GetName(filePolicy) == "Project file changes · Ask",
            "choice remains accessible on narrow English task");
        capture("local-ask-en", this);
        input.Text = "local-allow";
        await Pointer(send);
        await Wait("second review", () => app.Pending?.LocalOnly == true);
        priorApproval.RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
        Require(!app.Pending!.Answer.Task.IsCompleted, "approval from an earlier turn rejected");
        await Task.Delay(180);
        capture("local-review-en", this);
        await Pointer(Named(review, "Allow once"));
        await Wait("local write", () => app.Active == null);
        Require(File.ReadAllText(Path.Combine(checkedRoot, "local-allow.txt")) == "approved text", "approved file read back");
        var previousChoice = (MenuItem)((MenuFlyout)filePolicy!.Flyout!).Items[0]!;
        Select(null, checkedRoot);
        previousChoice.RaiseEvent(new RoutedEventArgs(MenuItem.ClickEvent));
        Require(db.FileReviewChoice(task.Id, checkedRoot) == true, "stale mode menu cannot alter previous task");
        input.Text = "local-auto";
        await Pointer(send);
        await Wait("automatic", () => app.Active == null || app.Pending != null);
        Require(app.Pending == null && File.ReadAllText(Path.Combine(checkedRoot, "local-auto.txt")) == "approved text",
            "another local task keeps normal file behavior");
        prefs.Chinese = true;
        LayoutApp();
        prefs.QueueByDefault = true;
        input.Text = "queue-interrupt";
        await Pointer(send);
        await Wait("queue interrupt ready", () => File.Exists(FileIn("interrupt-ready")));
        input.Text = "before stopping";
        await Pointer(send);
        var interruptedEdit = await EditQueue();
        interruptedEdit.Editor.Text = "after stopping";
        app.Stop();
        await Wait("stopped during edit", () => app.Active == null);
        await Pointer(Named(interruptedEdit.Window, "保存"));
        await Wait("saved after stop", () => editingQueue == null && !interruptedEdit.Window.IsVisible);
        var rowAfterStop = db.Waiting(selected!.Id).Single();
        Require(db.WaitingMessage(rowAfterStop)?.Content == "after stopping" && app.Active == null,
            "stop during edit saves only pending text and never replays");
        await Pointer(Named(queuePanel, "移除 after stopping"));
        var restart = Directory.CreateDirectory(Path.Combine(db.DirectoryPath, "recovery")).FullName;
        using (var store = new Store(restart))
        {
            store.PrepareQueue();
            var pending = new WaitingInput(a.Id, Store.Uuid(), Store.Uuid(), "reserved", false);
            store.Put(a);
            store.ChooseFileReview(a.Id, a.Root, true);
            store.ChooseFileReview(null, checkedRoot, true);
            try
            {
                store.StartRun(new(Store.Uuid(),"Interrupted admission",checkedRoot,"agent",Store.Now,Store.Uuid(),"running"),
                    new("user","rejected"), null, consumedDraft:new("wrong","", "agent", 0, 0, []));
            }
            catch (InvalidOperationException) { }
            Require(store.FileReviewChoice(null, checkedRoot) == true && store.Threads().Count == 1,
                "failed first admission preserves stricter review");
            store.QueueInput(pending, new("user", pending.Preview));
            store.QueueInput(pending with { Id = Store.Uuid(), Preview = "unsent" }, new("user", "unsent"));
            store.StartRun(a with { Run = pending.Id, Outcome = "running" }, new("user", pending.Preview), null);
        }
        using (var recovered = new Store(restart))
        {
            recovered.PrepareQueue();
            Require(recovered.Threads().Single().Outcome == "interrupted" &&
                recovered.Waiting(a.Id).Single().Preview == "unsent" && recovered.History(a.Id).Count == 1,
                "restart drops admitted input and retains unsent without replay");
            Require(recovered.FileReviewChoice(a.Id, a.Root) == true, "local review restored on reopen");
            Require(recovered.FileReviewChoice(a.Id, checkedRoot) == null, "different project cannot change review choice");
            recovered.Delete(a.Id);
            Require(recovered.FileReviewChoice(a.Id, a.Root) == null, "deleted task cannot be configured");
            var peer = recovered.New("Phone", checkedRoot, "agent") with { Run = Store.Uuid(), Outcome = "running" };
            recovered.StartRun(peer, new("user","test"), new("phone","project","grant",checkedRoot,1,false));
            Require(recovered.FileReviewChoice(peer.Id, checkedRoot) == null &&
                recovered.FileReviewChoice(null, checkedRoot) == true, "remote project task cannot take local review setting");
        }
        File.WriteAllLines(Path.Combine(db.DirectoryPath, "workflow-passed"), log);
    }

    private async Task CheckTextNavigation(Action<string, Window?> capture, Func<Button,Task> pointer,
        Action<bool,string> check, Func<string,Func<bool>,Task> wait, Func<Control,string,Button> named,
        string root, string withAttachment)
    {
        var source = db.New("Long source", "", "chat");
        var destination = db.New("Draft target", "", "chat");
        var web = db.New("Web scope", "", "chat") with { Outcome = "running", Run = Store.Uuid() };
        db.StartRun(web, new("user", "fixture"), null, webOperation: Store.Uuid());
        db.Put(web with { Outcome = "completed" });
        check(db.FileReviewChoice(web.Id, root) == null, "web task cannot acquire a local project review setting");
        Select(web with { Outcome = "completed" }, "");
        var webMessage = transcript.GetLogicalDescendants().OfType<SelectableTextBlock>().Single(t => t.Text == "fixture");
        check(webMessage.ContextMenu?.Items.Count == 1 &&
            transcript.GetLogicalDescendants().OfType<Button>().Single(b => b.Flyout is MenuFlyout).Flyout is MenuFlyout webActions &&
            webActions.Items.Count == 1, "web conversation offers no local draft reuse");

        db.New("Wrong project", root, "chat");
        db.New("Wrong mode", "", "plan");
        string paragraphs = string.Join("\n", Enumerable.Range(1,150).Select(n => $"第 {n} 段  合成项目记录 · 归档之前请确认上下文。"));
        db.Append(source.Id, new("user", paragraphs));
        Select(source, "");
        input.Text = paragraphs;
        input.SelectionStart = 0; input.SelectionEnd = 5;
        var original = input;
        var selection = input.SelectedText;
        void KeyTo(Control control, Key key, KeyModifiers modifiers = KeyModifiers.None) =>
            control.RaiseEvent(new KeyEventArgs { RoutedEvent = KeyDownEvent, Key = key, KeyModifiers = modifiers });
        await pointer(named(compose, "展开输入"));
        await Task.Delay(200);
        KeyTo(input, Key.Enter, KeyModifiers.Control);
        check(input == original && input.IsFocused && input.Bounds.Height > 300 && input.Text == paragraphs &&
            input.SelectedText == selection && app.Active == null, "expanded editor keeps selection and never submits Ctrl Enter");
        KeyTo(input, Key.F, KeyModifiers.Control);
        check(input.IsFocused && input.SelectedText == selection && !search.IsVisible && input.Bounds.Height > 300,
            "Ctrl F leaves expanded draft and selection alone");
        capture("expanded-input", this);
        KeyTo(input, Key.Escape);
        await Task.Delay(150);
        check(input.Bounds.Height <= 178 && input.SelectedText == selection && input.Text == paragraphs, "Escape restores composer");
        KeyTo(input, Key.F, KeyModifiers.Control);
        TextBox FindBox() => this.GetLogicalDescendants().OfType<TextBox>().Single(t => AutomationProperties.GetName(t) == "会话内查找");
        var find = FindBox();
        check(find.IsFocused, "Ctrl F targets conversation");
        find.Text = "合成项目记录";
        await wait("150 matches", () => this.GetLogicalDescendants().OfType<TextBlock>().Any(b => b.Text == "1 / 150"));
        KeyTo(find, Key.F3, KeyModifiers.Shift);
        await Task.Delay(300);
        check(this.GetLogicalDescendants().OfType<TextBlock>().Any(b => b.Text == "150 / 150") && scroll.Offset.Y > 1200,
            "reverse search reveals folded paragraph 150");
        capture("find-150", this);
        KeyTo(find, Key.Escape);
        check(input.SelectedText == selection && input.Text == paragraphs, "search keeps draft range");
        check(!db.Threads("attachment-snapshot").Any(t => t.Id == withAttachment) &&
            db.Threads("keep.txt").Any(t => t.Id == withAttachment), "sidebar search excludes hidden file body and keeps file names");
        Select(destination, "");
        input.Text = "Target";
        AttachFiles([Path.Combine(root, "keep.txt")]);
        KeyTo(input, Key.F, KeyModifiers.Control | KeyModifiers.Shift);
        check(search.IsFocused, "Ctrl Shift F opens task search");
        search.Text = "第 148 段";
        await Task.Delay(260);
        await pointer(named(taskMatches, source.Title));
        var locating = System.Diagnostics.Stopwatch.StartNew();
        await Task.Delay(300);
        bool Located() => selected?.Id == source.Id && !search.IsVisible && FindBox().Text == "第 148 段" &&
            scroll.Offset.Y > 1200 && input.SelectedText == selection;
        bool VisibleMatch()
        {
            var target = transcript.GetLogicalDescendants().OfType<SelectableTextBlock>().FirstOrDefault(b =>
                b.SelectionEnd > b.SelectionStart && b.Text?.Contains("第 148 段") == true);
            if (target == null || target.SelectionStart != target.Text!.IndexOf("第 148 段", StringComparison.Ordinal)) return false;
            var rect = target.TextLayout.HitTestTextPosition(target.SelectionStart);
            return target.TranslatePoint(rect.Position, scroll) is { } point && point.Y >= 0 && point.Y < scroll.Viewport.Height;
        }
        void TracePosition() => Console.WriteLine($"sidebar {locating.ElapsedMilliseconds}ms target={selected?.Id==source.Id}, " +
            $"hidden={!search.IsVisible}, term={FindBox().Text=="第 148 段"}, offset={scroll.Offset.Y:0}, " +
            $"max={scroll.ScrollBarMaximum.Y:0}, match={VisibleMatch()}, range={input.SelectedText==selection}");
        bool atDeadline = Located();
        TracePosition();
        if (!atDeadline || !VisibleMatch())
        {
            capture("sidebar-wait", this);
            await Task.Delay(850);
            TracePosition();
            capture("sidebar-after", this);
        }
        check(atDeadline && Located(), "sidebar body result opens target match and original range");
        check(VisibleMatch(), "paragraph 148 selected inside visible viewport");
        capture("sidebar-hit", this);
        KeyTo(FindBox(), Key.Escape);
        input.Text = "Additional";
        async Task MoveTarget()
        {
            ((MenuFlyout)more.Flyout!).Items.OfType<MenuItem>().Single(i => i.Header is "移动草稿")
                .RaiseEvent(new RoutedEventArgs(MenuItem.ClickEvent));
            await wait("move draft", () => moveDraftDialog != null);
            var modal = moveDraftDialog!;
            var list = modal.GetLogicalDescendants().OfType<ListBox>().Single();
            check(!list.Items.Contains("Web scope") && !list.Items.Contains("Wrong project") && !list.Items.Contains("Wrong mode"),
                "move excludes WebUI, other projects and modes");
            list.SelectedIndex = list.Items.IndexOf(destination.Title);
            await pointer(named(modal, "移动"));
        }
        await MoveTarget();
        await wait("attachment fence", () => moveDraftDialog == null);
        check(input.Text == "Additional" && drafts[destination.Id].Files.Length == 1 && drafts[destination.Id].Text == "Target",
            "destination attachment blocks moving either draft");
        Select(destination, "");
        await pointer(files.GetLogicalDescendants().OfType<Button>().Single());
        Select(source, "");
        await MoveTarget();
        await wait("append confirmation", () => moveDraftDialog?.Title == "追加草稿");
        await pointer(named(moveDraftDialog!, "取消"));
        await wait("move cancelled", () => moveDraftDialog == null);
        check(input.Text == "Additional" && drafts[destination.Id].Text == "Target", "cancel append preserves original drafts");
        await MoveTarget();
        await wait("append retry", () => moveDraftDialog?.Title == "追加草稿");
        await pointer(named(moveDraftDialog!, "追加"));
        await wait("move completed", () => moveDraftDialog == null && input.Text == "");
        Select(destination, "");
        check(input.Text == "Target\n\nAdditional" && attachments.Count == 0 && app.Active == null,
            "confirmed append preserves destination text, no attachments and no send");
    }

    private async Task CheckTemporaryNavigation(Action<string, Window?> capture, Func<Button,Task> pointer,
        Action<bool,string> check, Func<string,Func<bool>,Task> wait, Func<Control,string,Button> named, string root)
    {
        Select(null, root);
        AttachFiles([Path.Combine(root, "keep.txt")]);
        int baseline = db.Threads().Count;
        async Task<TemporarySession> Enter(string value)
        {
            input.Text = value;
            await pointer(named(this, "临时聊天"));
            await wait("temporary focus", () => temporary?.Editor?.IsFocused == true);
            var s = temporary!;
            check(s.Draft == value && s.Request == null && s.Profile == prefs.Current() && s.Turns.Count == 0 &&
                input.Text == "" && attachments.Count == 1 && db.Threads().Count == baseline, "temporary entry transfers only unsent text and model");
            return s;
        }
        void KeyTo(Control c, Key key, KeyModifiers mods) => c.RaiseEvent(new KeyEventArgs { RoutedEvent = KeyDownEvent, Key = key, KeyModifiers = mods });
        var preview = await Enter("scratch-preview");
        await Submit();
        KeyTo(preview.Editor!, Key.F, KeyModifiers.Control);
        check(app.Active == null && preview.Request == null && preview.Editor!.IsFocused &&
            !this.GetLogicalDescendants().OfType<TextBox>().Any(t => t.IsEffectivelyVisible && AutomationProperties.GetName(t) == "会话内查找"),
            "temporary editor isolated from normal submit and search");
        KeyTo(preview.Editor!, Key.Enter, KeyModifiers.Control);
        await wait("temporary reply", () => preview.Request == null && preview.Turns.Count == 2);
        check(named(preview.Panel!, "发送").Content is Viewbox, "temporary send uses labeled icon");
        var oldPanel = preview.Panel!;
        LayoutApp();
        await wait("temporary remount", () => preview.Editor!.IsFocused);
        check(preview == temporary && preview.Panel != oldPanel && preview.Turns.Last().Content == "temporary content" &&
            db.Threads("scratch-preview").Count == 0 && db.Threads("temporary content").Count == 0,
            "view rebuild preserves temporary reply outside history");
        await pointer(this.GetLogicalDescendants().OfType<Button>().Single(b => AutomationProperties.GetAutomationId(b) == "sidebar.settings"));
        await wait("temporary settings", () => OwnedWindows.Count == 1);
        OwnedWindows.Single().Close();
        await wait("temporary return", () => preview.Editor!.IsFocused);
        capture("temporary", this);
        await pointer(remoteFilter);
        check(!TemporaryChatActive && preview.Turns.Count == 0 && preview.Draft == "" && inCenter && attachments.Count == 1,
            "task center clears transient identity and keeps project file");
        ReturnToTask();
        var blocked = await Enter("scratch-blocked");
        KeyTo(blocked.Editor!, Key.Enter, KeyModifiers.Control);
        await wait("blocked request", () => File.Exists(Path.Combine(root, "scratch-ready")));
        var pending = blocked.Request!.Token;
        await Task.Delay(250);
        check(named(blocked.Panel!, "停止").Content is Viewbox, "temporary stop uses labeled icon");
        capture("temporary-busy", this);
        await pointer(newTask);
        check(pending.IsCancellationRequested && blocked.Request == null && !TemporaryChatActive && project == "" &&
            input.Text == "" && attachments.Count == 0, "navigation cancels inflight request without carrying project data");
        await pointer(named(projects, "新建任务 · Studio"));
        var saved = await Enter("scratch-keep");
        KeyTo(saved.Editor!, Key.Enter, KeyModifiers.Control);
        await wait("temporary retainable", () => saved.Request == null && saved.Turns.Count == 2);
        saved.Editor!.Text = "follow-up draft";
        using var fixture = new Microsoft.Data.Sqlite.SqliteConnection(new Microsoft.Data.Sqlite.SqliteConnectionStringBuilder
            { DataSource = Path.Combine(db.DirectoryPath, "desktop.sqlite"), Pooling = false }.ToString());
        fixture.Open();
        using var cmd = fixture.CreateCommand();
        cmd.CommandText = "CREATE TRIGGER fixture_keep BEFORE INSERT ON messages BEGIN SELECT RAISE(ABORT,'fixture'); END";
        cmd.ExecuteNonQuery();
        try
        {
            await pointer(named(saved.Panel!, "保留为会话"));
            await wait("keep rolled back", () => !saved.Saving && saved.Error.Length > 0);
            check(temporary == saved && saved.Turns.Count == 2 && db.Threads().Count == baseline, "failed Keep rolls back all inserts and leaves retry");
        }
        finally { cmd.CommandText = "DROP TRIGGER fixture_keep"; cmd.ExecuteNonQuery(); }
        await pointer(named(saved.Panel!, "保留为会话"));
        await wait("explicit keep", () => selected?.Id == saved.Id);
        check(!TemporaryChatActive && selected!.Root == "" && selected.Mode == "chat" && db.History(saved.Id).Count == 2 &&
            db.Threads().Count == baseline + 1 && input.Text == "follow-up draft" && attachments.Count == 0,
            "explicit Keep creates one independent conversation and no new provider call");
        Select(null, root);
        check(attachments.Single() == Path.Combine(root,"keep.txt") && string.IsNullOrEmpty(input.Text),
            "source attachment survives temporary chat and never joins its history");
        baseline++;
        async Task<TemporarySession> Begin(string sample)
        {
            var session = await Enter(sample);
            KeyTo(session.Editor!, Key.Enter, KeyModifiers.Control);
            await wait(sample, () => session.Partial.Length > 0 && session.Request != null);
            check(session.Submitted == sample && session.Editor!.IsEffectivelyVisible && session.Editor.IsEnabled &&
                session.Draft == "" && session.Editor.Text == "", sample + " running editor is empty and enabled");
            return session;
        }
        void Release(string name) => File.WriteAllText(Path.Combine(root, name + "-finish"), "");
        async Task Exit(TemporarySession current)
        {
            await pointer(named(current.Panel!, "结束"));
            await wait("discard prompt", () => exitPrompt?.IsVisible == true);
            await pointer(named(exitPrompt!, "放弃并退出"));
            await wait("discarded", () => !TemporaryChatActive && exitPrompt == null);
            check(current.Turns.Count == 0 && current.Draft == "" && current.Submitted == "" &&
                current.Request == null && db.Threads().Count == baseline && attachments.Count == 1,
                "discard clears only the in-memory session");
        }

        var reading = await Begin("scratch-read");
        await wait("scrollable partial", () => reading.Reader!.ScrollBarMaximum.Y > 400);
        var editor = reading.Editor!;
        editor.Text = "next while reading";
        editor.SelectionStart = 1;
        editor.SelectionEnd = 5;
        var original = reading.Request;
        KeyTo(editor, Key.Enter, KeyModifiers.Control);
        check(reading.Request == original && !original!.IsCancellationRequested &&
            reading.Submitted == "scratch-read" && reading.Draft == "next while reading",
            "Ctrl+Enter neither stops nor queues a follow-up");
        reading.Reader!.Offset = new(0, 120);
        await Task.Delay(200);
        LayoutApp();
        await wait("temporary reading rebuilt", () => reading.Editor != editor && reading.Editor!.IsFocused &&
            Math.Abs(reading.Reader!.Offset.Y - 120) < 2);
        check(reading.Editor!.SelectedText == "ext " && reading.Editor.Text == "next while reading" &&
            reading.Panel!.GetLogicalDescendants().OfType<SelectableTextBlock>().Any(b => b.Text == "scratch-read"),
            "rebuild preserves the reading position, original prompt and next selection");
        capture("temporary-reading", this);
        var stale = named(reading.Panel!, "停止");
        Release("scratch-read");
        await wait("reply finished while reading", () => reading.Request == null && reading.Turns.Count == 2);
        stale.RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
        await Task.Delay(180);
        check(reading.Editor.SelectedText == "ext " && reading.Draft == "next while reading" &&
            Math.Abs(reading.Reader.Offset.Y - 120) < 2 && reading.Turns[0].Content == "scratch-read" &&
            reading.Turns[1].Content.EndsWith("settled") && db.Threads().Count == baseline,
            "late stop cannot send, erase, save, or jump to latest");
        await Exit(reading);

        var stopping = await Begin("scratch-stop");
        stopping.Editor!.Text = "private next stop";
        await pointer(named(stopping.Panel!, "保留为会话"));
        check(stopping.Saving && stopping.Request != null, "Keep awaits only the live response");
        await pointer(named(stopping.Panel!, "停止"));
        Release("scratch-stop");
        check(!stopping.Saving && !stopping.Retry && stopping.Request == null && stopping.Turns.Count == 0 &&
            stopping.Editor.IsEnabled && stopping.Draft == "private next stop", "stop fences pending Keep and preserves unsent text");
        await Exit(stopping);

        var failed = await Begin("scratch-fail");
        failed.Editor!.Text = "private next fail";
        await pointer(named(failed.Panel!, "保留为会话"));
        Release("scratch-fail");
        await wait("incomplete reply", () => failed.Request == null && !failed.Saving && failed.Error.Length > 0);
        check(failed.Draft == "private next fail" && !failed.Retry && failed.Turns.Count == 0 &&
            failed.Editor.IsEnabled && db.Threads().Count == baseline, "broken stream cannot promote or relabel the next message as retry");
        await Exit(failed);

        var retry = await Begin("scratch-retry");
        Release("scratch-retry");
        await wait("retry original", () => retry.Request == null && retry.Error.Length > 0);
        check(retry.Draft == "scratch-retry" && retry.Retry && retry.Editor!.Text == "scratch-retry" &&
            retry.Turns.Count == 0 && db.Threads().Count == baseline, "failure with no follow-up restores the original prompt for an explicit retry");
        await Exit(retry);

        var leavingChat = await Begin("scratch-leave");
        leavingChat.Editor!.Text = "private next leave";
        var beforeLeave = leavingChat.Request!.Token;
        await pointer(named(leavingChat.Panel!, "保留为会话"));
        await pointer(remoteFilter);
        await wait("exit during keep", () => exitPrompt?.IsVisible == true);
        KeyTo(exitPrompt!, Key.Escape, KeyModifiers.None);
        await wait("continue editing", () => exitPrompt == null && leavingChat.Editor.IsFocused);
        check(!leavingChat.Saving && leavingChat.Draft == "private next leave" && !beforeLeave.IsCancellationRequested,
            "cancel exit preserves unsent text and revokes pending Keep");
        await pointer(named(leavingChat.Panel!, "保留为会话"));
        await pointer(remoteFilter);
        await wait("confirm exit during keep", () => exitPrompt?.IsVisible == true);
        await pointer(named(exitPrompt!, "放弃并退出"));
        await wait("switch away while keeping", () => inCenter && exitPrompt == null && !TemporaryChatActive);
        Release("scratch-leave");
        ReturnToTask();
        check(beforeLeave.IsCancellationRequested && leavingChat.Draft == "" && db.Threads().Count == baseline,
            "confirmed navigation cancels the in-flight turn and pending Keep");

        var pendingSave = await Begin("scratch-save");
        pendingSave.Editor!.Text = "ordinary follow-up";
        pendingSave.Editor.SelectionStart = 2;
        pendingSave.Editor.SelectionEnd = 6;
        await pointer(named(pendingSave.Panel!, "保留为会话"));
        check(pendingSave.Saving && !pendingSave.Editor.IsEnabled && db.Threads().Count == baseline,
            "explicit Keep defers all storage until completion");
        capture("temporary-keeping", this);
        Release("scratch-save");
        await wait("deferred keep", () => !TemporaryChatActive && selected?.Id == pendingSave.Id);
        check(db.History(pendingSave.Id).Count == 2 && db.Threads().Count == baseline + 1 &&
            input.Text == "ordinary follow-up" && input.SelectedText == "dina" && attachments.Count == 0 && app.Active == null,
            "one explicit Keep transfers the next draft and selection without submitting it");
        Select(null, root);
        check(attachments.Single() == Path.Combine(root, "keep.txt") && string.IsNullOrEmpty(input.Text),
            "deferred Keep does not absorb the project attachment");
    }

    private async Task CheckOfficeNavigation(Action<string, Window?> capture, Func<Button,Task> pointer,
        Action<bool,string> check, Func<string,Func<bool>,Task> wait, Func<Control,string,Button> named)
    {
        var root = Path.Combine(Path.GetTempPath(), "Office");
        if (!Program.Smoke || !Directory.Exists(root)) throw new InvalidOperationException();
        Select(null, root);
        int baseline = db.Threads().Count;
        await ChooseInspectorAction("files");
        await wait("office browser", () => workspaceBrowser != null);
        var win = workspaceBrowser!;
        T? ById<T>(string name) where T : Control => win.GetLogicalDescendants().OfType<T>().FirstOrDefault(b =>
            AutomationProperties.GetAutomationId(b) == name);
        var list = ById<ListBox>("workspace.entries")!;
        foreach (var (file, old) in new[]{("Report.docx","Report draft"),("Costs.xlsx","Cost draft"),("Plan.pptx","Plan draft")})
        {
            await wait("file " + file, () => list.Items.Contains(file));
            list.SelectedIndex = list.Items.IndexOf(file);
            await wait("preview " + file, () => ById<TextBox>("document.value")?.Text == old);
            var editor = ById<TextBox>("document.value")!;
            var next = "Reviewed " + Path.GetFileNameWithoutExtension(file);
            editor.Text = next;
            var extension = Path.GetExtension(file);
            await Task.Delay(200);
            capture("edit-" + extension[1..], this);
            await pointer(ById<Button>("document.save")!);
            var copy = Path.GetFileNameWithoutExtension(file) + " - 副本" + extension;
            await wait("save " + file, () => list.SelectedItem as string == copy &&
                ById<TextBlock>("workspace.filename")?.Text == copy && ById<TextBox>("document.value")?.Text == next);
            check(editor.Text == old && File.Exists(Path.Combine(root, file)), "clean original after Save a Copy " + extension);
            check(ById<TextBlock>("workspace.status")?.Text?.StartsWith("已另存并核对") == true,
                "verified copy selected automatically " + extension);
            await Task.Delay(170);
            capture("reopened-" + extension[1..], this);
            check(ById<Button>("document.save")?.IsEnabled == false, "reopened edited copy " + extension);
        }
        CloseFiles();
        await wait("office closed", () => workspaceBrowser == null);
        check(project == root && attachments.Count == 0 && app.Active == null && db.Threads().Count == baseline,
            "local Office edit creates no task or implicit attachment");
    }
}
