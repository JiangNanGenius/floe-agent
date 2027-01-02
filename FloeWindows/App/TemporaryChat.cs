// SPDX-License-Identifier: MPL-2.0
using Avalonia.Automation;
using Avalonia.Input;
using Avalonia.VisualTree;
using Avalonia.Interactivity;

namespace Floe.Windows;

internal sealed partial class Store
{
    // Only explicit Keep crosses the durable boundary. No project, execution grant, draft or tool data.
    internal Conversation PromoteTemporaryChat(string id, string title, IReadOnlyList<Message> turns)
    {
        if (turns.Count == 0 || turns.Count % 2 != 0) throw new InvalidDataException();
        var item = new Conversation(id, title, "", "chat", Now);
        Exec("BEGIN IMMEDIATE");
        try
        {
            Exec("INSERT INTO threads(id,title,root,mode,updated) VALUES(@p0,@p1,'','chat',@p2)", id, title, item.Updated);
            for (int i = 0; i < turns.Count; i++)
            {
                var message = turns[i];
                if (message.Role != (i % 2 == 0 ? "user" : "assistant") ||
                    message.Images != null || message.Attachments != null) throw new InvalidDataException();
                Append(id, message);
            }
            RememberSelection(item, "");
            Exec("COMMIT");
            return item;
        }
        catch { Exec("ROLLBACK"); throw; }
    }
}

internal sealed partial class Workbench
{
    private sealed class TemporarySession(ModelProfile? profile, string draft)
    {
        internal readonly string Id = Store.Uuid();
        internal readonly List<Message> Turns = [];
        internal ModelProfile? Profile = profile;
        internal string Draft = draft, Submitted = "", Partial = "", Error = "";
        internal (int Start, int End) SubmittedSelection;
        internal ScrollViewer? Reader;
        internal bool Saving, Retry;
        internal CancellationTokenSource? Request;
        internal Grid? Panel;
        internal Control? Ordinary;
        internal TextBox? Editor;
        internal Action? Paint, Detach;
    }

    private Button temporaryEntry = new();
    private TemporarySession? temporary;
    private TemporarySession? leaving;
    private Window? exitPrompt;

    // Only genuinely unsent text needs confirmation, even during a reply.
    private bool CheckTemporaryExit(Action proceed)
    {
        if (temporary is not { } s || leaving == s || string.IsNullOrWhiteSpace(s.Draft)) return false;
        // An exit attempt fences a pending Keep, including while its request settles.
        if (s.Saving) { s.Saving = false; s.Paint?.Invoke(); }
        if (exitPrompt != null) { exitPrompt.Activate(); return true; }
        var panel = new StackPanel { Spacing = 16 };
        var caption = T("放弃未发送的草稿？", "Discard unsent draft?");
        var dialog = exitPrompt = Dialog(caption, panel, 420, 220);
        if (Program.Smoke && !ShowActivated) dialog.ShowActivated = false;
        var stay = Do(T("保留编辑", "Keep editing"), () => dialog.Close(false), true);
        panel.Children.Add(Text(caption, 18, true));
        panel.Children.Add(Plain(T("离开会清除临时聊天。", "Leaving clears this temporary chat.")));
        panel.Children.Add(Row(stay, Do(T("放弃并退出", "Discard & leave"), () => dialog.Close(true))));
        dialog.Opened += (_, _) => stay.Focus();
        dialog.KeyDown += (_, e) => { if (e.Key == Key.Escape) { e.Handled = true; dialog.Close(false); } };
        _ = Decide();
        return true;

        async Task Decide()
        {
            try
            {
                bool discard = await dialog.ShowDialog<bool>(this);
                if (temporary != s || Exiting || closing) return;
                if (!discard) { s.Editor?.Focus(); return; }
                leaving = s;
                proceed();
            }
            catch (Exception ex) when (ex is InvalidOperationException or IOException or Microsoft.Data.Sqlite.SqliteException)
            {
                if (!Exiting) Notice(T("无法离开，请重试。", "Could not leave. Try again."), true);
            }
            finally { leaving = null; exitPrompt = null; }
        }
    }
    internal bool TemporaryChatActive => temporary != null;

    internal Task OpenTemporaryChat()
    {
        if (temporary != null) { temporary.Editor?.Focus(); return Task.CompletedTask; }
        if (closing || Exiting || updating || preparing || app.Active != null)
        {
            Notice(T("请等待当前任务结束。", "Wait for the current task to finish."));
            return Task.CompletedTask;
        }
        // Never take attachment paths, project, queue, durable prompts, prior history or approvals.
        notifications?.CloseAll();
        CloseTaskBrowser();
        CloseTextFlow();
        if (!FlushDraft(transfer: true)) { LayoutApp(); return Task.CompletedTask; }
        draftMenuVersion++;
        temporary = new(prefs.Current(), input.Text ?? "");
        try
        {
            RestoreTemporaryChat();
            LoadThreads();
            bool undo = input.IsUndoEnabled;
            input.IsUndoEnabled = false;
            input.Text = "";
            input.IsUndoEnabled = undo;
            draftSelections.Remove(DraftTextKey);
        }
        catch
        {
            DiscardTemporaryChat();
            Notice(T("无法打开临时聊天。", "Could not open temporary chat."), true);
        }
        return Task.CompletedTask;
    }

    private static void UnmountTemporary(TemporarySession s)
    {
        s.Detach?.Invoke();
        s.Detach = s.Paint = null;
        var edit = s.Editor;
        s.Editor = null;
        s.Reader = null;
        if (edit != null) edit.Text = "";
        if (s.Panel?.Parent is Grid parent) parent.Children.Remove(s.Panel);
        if (s.Ordinary != null) s.Ordinary.IsVisible = true;
        s.Ordinary = null;
        s.Panel = null;
    }

    internal void DiscardTemporaryChat()
    {
        var s = temporary;
        if (s == null) return;
        temporary = null;
        if (exitPrompt?.IsVisible == true) exitPrompt.Close(false);
        var pending = s.Request;
        s.Request = null;
        s.Turns.Clear();
        s.Draft = s.Submitted = s.Partial = s.Error = "";
        s.Saving = false;
        s.Profile = null;
        UnmountTemporary(s);
        temporaryReturn = new();
        UpdateActiveReturn();
        pending?.Cancel();
    }

    private async Task KeepTemporary(TemporarySession s)
    {
        if (s != temporary || s.Saving || exitPrompt != null || closing || Exiting ||
            (s.Request == null && s.Turns.Count == 0) || s.Editor is not { } editor ||
            TextFlowView.Composing(editor)) return;
        // An explicit Keep can wait for this turn only. Stop, failure and
        // navigation revoke it. No incomplete pair is eligible for storage.
        s.Saving = true;
        s.Error = "";
        s.Paint?.Invoke();
        if (s.Request != null) return;
        // Yield before the bounded synchronous transaction. Navigation fences queued saves too.
        await Dispatcher.UIThread.InvokeAsync(() => { }, DispatcherPriority.Background);
        if (s != temporary || Exiting || closing || !s.Saving || exitPrompt != null) return;
        Conversation item;
        try
        {
            item = db.PromoteTemporaryChat(s.Id, RuntimeText(s.Turns[0].Content.Trim().Split('\n')[0], 56), s.Turns);
        }
        catch
        {
            if (s != temporary) return;
            s.Saving = false;
            s.Error = T("未能保留，请检查存储空间后重试。", "Not saved. Check free space and retry.");
            s.Paint?.Invoke();
            return;
        }
        if (s != temporary) return;
        string draft = s.Draft;
        int start = editor.SelectionStart, end = editor.SelectionEnd;
        ResetHistory();
        leaving = s;
        try { Select(item, ""); }
        finally { leaving = null; }
        if (selected?.Id != item.Id || TemporaryChatActive) return;
        input.Text = draft;
        input.SelectionStart = Math.Min(start, draft.Length);
        input.SelectionEnd = Math.Min(end, draft.Length);
        FocusComposer();
    }

    private static void RestoreFailedPrompt(TemporarySession s)
    {
        // Never overwrite a follow-up or an active IME composition.
        if (s.Draft.Length != 0 || s.Editor is not { } edit || TextFlowView.Composing(edit)) return;
        edit.Text = s.Submitted;
        edit.SelectionStart = s.SubmittedSelection.Start;
        edit.SelectionEnd = s.SubmittedSelection.End;
        s.Retry = true;
    }

    private void StopTemporary(TemporarySession s, CancellationTokenSource request)
    {
        if (temporary != s || s.Request != request) return;
        s.Request = null;
        s.Partial = "";
        s.Saving = false;
        request.Cancel();
        RestoreFailedPrompt(s);
        s.Submitted = "";
        s.Paint?.Invoke();
        s.Editor?.Focus();
    }

    private async Task SubmitTemporary(TemporarySession s)
    {
        if (s != temporary || s.Saving || Exiting || closing || exitPrompt != null ||
            s.Request != null || s.Editor is not { } editor || TextFlowView.Composing(editor)) return;
        string prompt = s.Draft.Trim();
        if (prompt.Length == 0) return;
        if (s.Profile is not { } profile || !profile.Primary || !prefs.Models.Contains(profile))
        {
            s.Error = T("请选择可用的模型。", "Choose an available model.");
            s.Paint?.Invoke();
            return;
        }
        if (prompt.Length > 65536 || s.Turns.Sum(m => m.Content.Length) + prompt.Length > 512 * 1024)
        {
            s.Error = T("对话过长，请缩短内容或保留后再继续。", "Shorten the text or keep this conversation to continue.");
            s.Paint?.Invoke();
            return;
        }
        using var request = new CancellationTokenSource(TimeSpan.FromMinutes(3));
        s.Request = request;
        s.Submitted = s.Draft;
        s.SubmittedSelection = (editor.SelectionStart, editor.SelectionEnd);
        s.Partial = s.Error = "";
        s.Retry = false;
        editor.Text = "";
        s.Paint?.Invoke();
        editor.Focus();
        bool complete = false;
        bool Current() => temporary == s && s.Request == request;
        try
        {
            using var client = new HttpClient(new SocketsHttpHandler { AllowAutoRedirect = false, UseCookies = false,
                ConnectTimeout = TimeSpan.FromSeconds(20) }) { Timeout = Timeout.InfiniteTimeSpan };
            var provider = new TemporaryChatProvider(client, profile, Endpoint(profile.BaseUrl), prefs.SearchEndpoint);
            var reply = await provider.Reply(db.Key(profile.Id), s.Turns, prompt, text =>
            {
                if (Current()) { s.Partial = text; s.Paint?.Invoke(); }
            }, request.Token);
            request.Token.ThrowIfCancellationRequested();
            if (!Current()) return;
            s.Turns.Add(new("user", prompt));
            s.Turns.Add(new("assistant", reply));
            complete = true;
        }
        catch (Exception e)
        {
            if (!Current()) return;
            s.Saving = false;
            RestoreFailedPrompt(s);
            s.Error = e switch
            {
                OperationCanceledException => T("等待回复超时，请重试。", "Response timed out. Try again."),
                HttpRequestException { StatusCode: System.Net.HttpStatusCode.Unauthorized or System.Net.HttpStatusCode.Forbidden }
                    => T("请检查模型密钥和权限。", "Check the model key and permissions."),
                HttpRequestException { StatusCode: System.Net.HttpStatusCode.TooManyRequests }
                    => T("请求过多，请稍后再试。", "Too many requests. Retry later."),
                _ => T("无法完成回复，请重试或切换模型。", "Could not finish the reply. Retry or switch models.")
            };
        }
        finally
        {
            if (Current())
            {
                s.Request = null;
                s.Partial = s.Submitted = "";
                bool keep = complete && s.Saving;
                s.Saving = false;
                if (keep) await KeepTemporary(s);
                else s.Paint?.Invoke();
            }
        }
    }

    internal void RestoreTemporaryChat()
    {
        if (temporary is not { } s) return;
        int start = s.Editor?.SelectionStart ?? s.Draft.Length;
        int end = s.Editor?.SelectionEnd ?? s.Draft.Length;
        double? reading = s.Reader is { } old && old.ScrollBarMaximum.Y - old.Offset.Y >= 96 ? old.Offset.Y : null;
        UnmountTemporary(s);
        var regular = shell.Children.First(c => Grid.GetColumn(c) == 1);
        s.Ordinary = regular;
        regular.IsVisible = false;
        var panel = s.Panel = Place(shell, GridOf("*", "52,*,Auto"), 1);
        panel.Background = Surface;
        AddWash(panel);
        bool Here() => temporary == s && s.Panel == panel;
        var header = GridOf("Auto,*,Auto,Auto,Auto");
        header.MaxWidth = 800;
        var reveal = Place(header, IconAction("side", T("显示侧栏", "Show sidebar"), () =>
        {
            if (Here()) SetSidebar(false);
            return Task.CompletedTask;
        }));
        reveal.IsVisible = collapsed;
        var side = sidebar;
        void SideChanged(object? sender, AvaloniaPropertyChangedEventArgs e)
        {
            if (Here() && e.Property == IsVisibleProperty) reveal.IsVisible = !side.IsVisible;
        }
        side.PropertyChanged += SideChanged;
        s.Detach = () => side.PropertyChanged -= SideChanged;
        var titleLabel = Place(header, Single(T("临时聊天", "Temporary chat"), 15, true), 1);
        ToolTip.SetTip(titleLabel, T("离开即清除。消息会发送至所选模型服务。", "Cleared when you leave. Messages go to the selected provider."));
        var keep = Place(header, ButtonOf(T("保留为会话", "Keep as saved chat"), () => Here() ? KeepTemporary(s) : Task.CompletedTask), 2);
        keep.Foreground = Accent;
        AddRibbon(header,1,titleLabel,120);
        void EndChat()
        {
            if (!Here() || CheckTemporaryExit(EndChat)) return;
            DiscardTemporaryChat();
            LayoutApp();
            FocusComposer();
        }
        Place(header, Do(T("结束", "End"), EndChat), 3);
        temporaryReturn = Place(header, new Border(), 4);
        UpdateActiveReturn();
        Place(panel, new Border { Child = header, Padding = new(20, 0), BorderBrush = Edge, BorderThickness = new(0, 0, 0, 1) });

        var history = new StackPanel { MaxWidth = 780, Margin = new(22, 14), Spacing = 16 };
        var scrollView = s.Reader = Place(panel, new ScrollViewer { Content = history }, 0, 1);
        var empty = Place(panel, Text(T("离开后清除", "Cleared when you leave"), 15), 0, 1);
        empty.HorizontalAlignment = HorizontalAlignment.Center;
        empty.Foreground = Muted;
        var reply = Plain("");
        var footer = Place(panel, new StackPanel { MaxWidth = 780, Margin = new(20, 8, 20, 18), Spacing = 8 }, 0, 2);
        var warning = Text("", 13);
        warning.Foreground = PendingInk;
        footer.Children.Add(warning);
        var composer = GridOf("*,Auto", "Auto,Auto");
        var edit = s.Editor = Place(composer, new TextBox { Text = s.Draft, AcceptsReturn = true, IsUndoEnabled = false,
            Watermark = T("发送临时消息", "Temporary message"), TextWrapping = TextWrapping.Wrap,
            Background = GroupColor, BorderThickness = new(0), MinHeight = 44, MaxHeight = 158, Margin = new(0, 0, 0, 6) });
        foreach (var resource in new[] { "TextControlBorderBrushFocused", "TextControlBorderBrushPointerOver",
            "TextControlBackgroundFocused", "TextControlBackgroundPointerOver" }) edit.Resources[resource] = Brushes.Transparent;
        edit.Resources["TextControlBorderThemeThicknessFocused"] = new Thickness(0);
        AutomationProperties.SetName(edit, T("临时消息", "Temporary message"));
        edit.ClearSelectionOnLostFocus = false;
        edit.SelectionStart = Math.Min(start, s.Draft.Length);
        edit.SelectionEnd = Math.Min(end, s.Draft.Length);
        var models = prefs.Models.Where(m => m.Primary).ToArray();
        var choose = Place(composer, new ComboBox { ItemsSource = models.Select(m => m.Name).ToArray(),
            SelectedIndex = Array.FindIndex(models, m => m == s.Profile), PlaceholderText = T("选择模型", "Choose model"),
            MaxWidth = 270, HorizontalAlignment = HorizontalAlignment.Left }, 0, 1);
        AutomationProperties.SetName(choose, T("模型", "Model"));
        var sendButton = Place(composer, ButtonOf("", () => Here() ? SubmitTemporary(s) : Task.CompletedTask, true), 1);
        StyleSendButton(sendButton);
        var tray = Box(composer, GroupColor, 12, 18);
        tray.BorderThickness = new(1);
        tray.BorderBrush = Edge;
        StyleComposer(tray,edit,18);
        footer.Children.Add(tray);
        if (models.Length == 0)
            footer.Children.Add(ButtonOf(T("配置模型", "Configure models"), async () =>
            {
                if (!Here()) return;
                await ModelSettings();
                if (temporary == s)
                {
                    s.Profile = prefs.Current();
                    RestoreTemporaryChat();
                }
            }));
        int rendered = -1;
        Button? stopButton = null;
        CancellationTokenSource? displayedRequest = null;
        void Paint()
        {
            if (!Here()) return;
            bool waiting = s.Request != null;
            double offset = scrollView.Offset.Y;
            bool bottom = reading == null && scrollView.ScrollBarMaximum.Y - offset < 96;
            if (rendered != s.Turns.Count || waiting != (reply.Parent != null))
            {
                history.Children.Clear();
                rendered = s.Turns.Count;
                foreach (var message in s.Turns)
                {
                    if (message.Role == "user")
                    {
                        var bubble = Box(Plain(TranscriptText(message.Content)), bubbleFill, 14, 16);
                        bubble.HorizontalAlignment = HorizontalAlignment.Right;
                        bubble.MaxWidth = 600;
                        history.Children.Add(bubble);
                    }
                    else history.Children.Add(Plain(TranscriptText(message.Content)));
                }
                if (waiting)
                {
                    var bubble = Box(Plain(TranscriptText(s.Submitted.Trim())), bubbleFill, 14, 16);
                    bubble.HorizontalAlignment = HorizontalAlignment.Right;
                    bubble.MaxWidth = 600;
                    history.Children.Add(bubble);
                    history.Children.Add(reply);
                }
            }
            empty.IsVisible = !waiting && rendered == 0;
            if (waiting) reply.Text = s.Partial.Length == 0 ? T("正在回复…", "Replying…") : TranscriptText(s.Partial);
            warning.Text = s.Error;
            warning.IsVisible = s.Error.Length > 0;
            keep.Content = s.Saving ? T("正在保留…", "Saving…") : T("保留为会话", "Keep as saved chat");
            keep.IsEnabled = !s.Saving && (waiting || rendered > 0);
            choose.IsEnabled = !waiting && !s.Saving;
            edit.IsEnabled = !s.Saving;
            // Distinct controls prevent a pointer release across completion
            // from sending the next draft or stopping a later turn.
            if (displayedRequest != s.Request)
            {
                if (stopButton != null) composer.Children.Remove(stopButton);
                displayedRequest = s.Request;
                sendButton.IsVisible = !waiting;
                if (s.Request is { } owner)
                {
                    stopButton = Place(composer, Do("", () => { if (Here()) StopTemporary(s, owner); }), 1);
                    StyleSendButton(stopButton);
                    Hint(stopButton, T("停止", "Stop"));
                    stopButton.Background = Brushes.Transparent;
                    stopButton.Content = Glyph("stop", Dark ? Brushes.Salmon : Brushes.Firebrick, 18);
                }
                else stopButton = null;
            }
            var glyph = s.Retry ? "retry" : "up";
            if (!Equals(sendButton.Tag, glyph))
            {
                sendButton.Tag = glyph;
                Hint(sendButton, s.Retry ? T("重试", "Retry") : T("发送", "Send"));
                sendButton.Background = navFill;
                sendButton.Content = Glyph(glyph, navLabel, 18);
            }
            sendButton.IsEnabled = !waiting && !s.Saving && !string.IsNullOrWhiteSpace(s.Draft) && choose.SelectedIndex >= 0;
            if (bottom && (waiting || rendered > 0)) Dispatcher.UIThread.Post(() =>
            {
                if (Here() && scrollView.Offset.Y >= offset) scrollView.ScrollToEnd();
            }, DispatcherPriority.Loaded);
        }
        s.Paint = Paint;
        edit.PropertyChanged += (_, change) =>
        {
            if (!Here() || edit != s.Editor || change.Property != TextBox.TextProperty || s.Saving) return;
            s.Draft = edit.Text ?? "";
            if (s.Request != null) return;
            if (s.Retry || s.Error.Length > 0)
            {
                s.Retry = false;
                s.Error = "";
                Paint();
            }
            else sendButton.IsEnabled = !s.Saving && !string.IsNullOrWhiteSpace(s.Draft) && choose.SelectedIndex >= 0;
        };
        edit.AddHandler(KeyDownEvent, async (_, e) =>
        {
            if (!Here() || e.Key != Key.Enter || e.KeyModifiers != KeyModifiers.Control) return;
            e.Handled = true;
            await SubmitTemporary(s);
        }, RoutingStrategies.Tunnel);
        choose.SelectionChanged += (_, _) =>
        {
            if (!Here() || s.Request != null || s.Saving) return;
            s.Profile = models.ElementAtOrDefault(choose.SelectedIndex);
            s.Error = "";
            Paint();
        };
        Paint();
        Dispatcher.UIThread.Post(() =>
        {
            if (!Here()) return;
            if (reading is { } position) scrollView.Offset = new(0, position);
            reading = null;
            if (!OwnedWindows.Any() && !s.Saving) edit.Focus();
        }, DispatcherPriority.Loaded);
    }
}
