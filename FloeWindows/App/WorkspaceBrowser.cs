// SPDX-License-Identifier: MPL-2.0
using Avalonia.Automation;
using Avalonia.Input;
using Avalonia.Media.Imaging;
using System.Diagnostics;
using Floe.Windows.Host;

namespace Floe.Windows;

internal sealed partial class Workbench
{
    private sealed record WorkspaceAttachment(WorkspaceFolder Folder, string Relative, string Hash);
    private readonly Dictionary<(string Draft, string Path), WorkspaceAttachment> workspaceAttachments = [];
    private Window? workspaceBrowser;

    private void RememberWorkspace(string root)
    {
        if (string.IsNullOrEmpty(root)) return;
        try { db.RememberLocalRoot(root); }
        catch (Microsoft.Data.Sqlite.SqliteException) { Notice(T("无法保存工作区。", "Could not save workspace."), true); }
    }

    private IReadOnlyList<string> WorkspaceRoots() => db.LocalRoots();

    // Keep original picker attachments supported. A browser selection additionally
    // binds the bytes seen by the user to this conversation, root and revision.
    private async Task<byte[]> ReadAttachmentBytes(string path, long remaining)
    {
        string draft = DraftKey;
        var prior = workspaceAttachments.GetValueOrDefault((draft, path));
        var restored = draftVersions.GetValueOrDefault((draft, path));
        string scope = project;
        string failure = T("附件已更改、不可读或合计超过 8 MB，请重新选择。",
                           "Attachment changed, unreadable or over the 8 MB total. Select it again.");
        try
        {
            byte[] bytes = await Task.Run(() =>
            {
                if (prior != null)
                {
                    var data = prior.Folder.Read(prior.Relative, remaining, CancellationToken.None);
                    if (Utf8Text.Sha256Hex(data) != prior.Hash) throw new IOException();
                    return data;
                }
                if (restored != null)
                {
                    if (!WorkspaceFolder.Paths.Equals(scope, restored.Project) || restored.Digest == null)
                        throw new IOException();
                    if (restored.Relative != null)
                    {
                        var folder = new WorkspaceFolder(scope);
                        if (folder.Version != restored.Stamp) throw new IOException();
                        return folder.Read(restored.Relative, remaining, CancellationToken.None);
                    }
                }
                using var stream = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.Read);
                if (!stream.CanSeek) throw new IOException();
                long size = stream.Length;
                if (size > Math.Min(remaining, WorkspaceFolder.MaxBytes)) throw new IOException();
                var result = new byte[checked((int)size)];
                stream.ReadExactly(result);
                return result;
            });
            if (closing || Exiting || draft != DraftKey || project != scope ||
                restored != draftVersions.GetValueOrDefault((draft, path)) ||
                (prior == null && restored != null && Utf8Text.Sha256Hex(bytes) != restored.Digest) ||
                prior != workspaceAttachments.GetValueOrDefault((draft, path)))
                throw new IOException();
            return bytes;
        }
        catch (Exception e) when (e is not OutOfMemoryException) { throw new IOException(failure); }
    }

    // Call after the owner has cleared or submitted the corresponding draft.
    private void ForgetWorkspaceAttachments(string draft)
    {
        foreach (var key in draftVersions.Keys.Where(k => k.Draft == draft).ToArray())
            draftVersions.Remove(key);
        foreach (var key in workspaceAttachments.Keys.Where(k => k.Draft == draft).ToArray())
            workspaceAttachments.Remove(key);
    }

    private async Task BrowseWorkspace(string root, Window? browseFrom = null)
    {
        if (closing || updating || Exiting) return;
        if (workspaceBrowser != null) { workspaceBrowser.Activate(); return; }
        bool detached = browseFrom != null;
        if (detached && root.Length == 0) return;
        if (root.Length == 0)
        {
            string pickerOwner = DraftKey;
            var body = new StackPanel { Spacing = 6 };
            var picker = Dialog(T("工作区", "Workspaces"), body, 580, 440);
            var roots = WorkspaceRoots();
            if (roots.Count == 0) body.Children.Add(Text(T("暂无工作区", "No workspaces yet")));
            foreach (string path in roots)
            {
                var row = Do("", () => picker.Close(path));
                row.HorizontalAlignment = HorizontalAlignment.Stretch;
                row.HorizontalContentAlignment = HorizontalAlignment.Left;
                row.Content = new StackPanel { Children = { Text(WorkspaceLabel(path), 14, true), Text(path, 12) } };
                body.Children.Add(row);
            }
            workspaceBrowser = picker;
            string? choice;
            try { choice = await picker.ShowDialog<string?>(this); }
            finally { workspaceBrowser = null; }
            if (!closing && !Exiting && !updating && pickerOwner == DraftKey && choice != null && roots.Contains(choice))
            {
                RememberWorkspace(choice);
                remoteOnly = false;
                Select(null, choice);
            }
            return;
        }

        if (!WorkspaceFolder.LocalName(root, out var normalized)) return;
        bool MatchesProject() => WorkspaceFolder.LocalName(project, out var current) &&
                                 WorkspaceFolder.Paths.Equals(normalized, current);
        if (detached)
        {
            if (!WorkspaceRoots().Contains(normalized, WorkspaceFolder.Paths)) return;
        }
        else if (!MatchesProject())
        {
            if (!WorkspaceRoots().Contains(normalized, WorkspaceFolder.Paths)) return;
            remoteOnly = false;
            Select(null, normalized);
            RememberWorkspace(normalized);
        }
        string draft = DraftKey, store = db.DirectoryPath;
        string? owner = detached ? null : selected?.Id;
        var window = new Window {
            Title = WorkspaceLabel(normalized), Icon = Icon,
            Width = 920, Height = 600, MinWidth = 610, MinHeight = 390,
            WindowStartupLocation = WindowStartupLocation.CenterOwner,
            Background = Surface, Foreground = Ink
        };
        var grid = GridOf("*", "Auto,*,Auto");
        grid.Margin = new(16);
        window.Content = grid;
        var toolbar = Place(grid, GridOf("Auto,*,Auto"));
        var crumb = Place(toolbar, Text("", 14, true), 1);
        crumb.Margin = new(8, 0);
        crumb.MaxLines = 2;
        crumb.TextTrimming = TextTrimming.CharacterEllipsis;
        var panes = Place(grid, GridOf("2*,3*"), 0, 1);
        panes.Margin = new(0, 10);
        var list = Place(panes, new ListBox { Background = PanelColor, BorderThickness = new(0) });
        var preview = Place(panes, new Grid { RowDefinitions = new("Auto,*,Auto"), Margin = new(16, 0, 0, 0) }, 1);
        var label = Place(preview, Text("", 14, true));
        label.MaxLines = 2;
        label.TextTrimming = TextTrimming.CharacterEllipsis;
        var view = Place(preview, new ContentControl { Margin = new(0, 8),
            HorizontalContentAlignment = HorizontalAlignment.Stretch,
            VerticalContentAlignment = VerticalAlignment.Stretch }, 0, 1);
        var actions = Place(preview, new WrapPanel(), 0, 2);
        var footer = Place(grid, GridOf("*,Auto"), 0, 2);
        var info = Place(footer, Text("", 12));
        info.Foreground = Muted;
        var done = Place(footer, Do(detached ? T("返回", "Back") : T("完成", "Done"), () => window.Close()), 1);
        AutomationProperties.SetAutomationId(done, "workspace.done");
        AutomationProperties.SetAutomationId(list, "workspace.entries");
        AutomationProperties.SetAutomationId(view, "workspace.preview");
        AutomationProperties.SetAutomationId(info, "workspace.status");
        string folder = ".";
        bool changes = false, closed = false;
        WorkspaceFolder? source = null;
        Bitmap? bitmap = null;
        CancellationTokenSource? loading = null;
        List<WorkspaceFolder.Item> rows = [];
        bool Current() => !closed && !Exiting && !closing && !updating && DraftKey == draft &&
            (detached ? browseFrom!.IsVisible : MatchesProject());
        CancellationToken Begin()
        {
            loading?.Cancel();
            loading?.Dispose();
            loading = new();
            ClearPreview();
            info.Text = "";
            return loading.Token;
        }
        void ClearPreview()
        {
            actions.IsEnabled = true;
            actions.Children.Clear();
            label.Text = "";
            view.Content = null;
            bitmap?.Dispose();
            bitmap = null;
        }
        bool Fresh(CancellationToken token) => !token.IsCancellationRequested && Current();
        void Failure(CancellationToken token)
        {
            if (!Fresh(token)) return;
            ClearPreview();
            info.Text = T("文件已更改、受限、损坏或过大。请刷新后重试。",
                          "Item changed, restricted, damaged or too large. Refresh and try again.");
        }

        Button up = null!, filesButton = null!, changesButton = null!;
        up = Place(toolbar, ButtonOf(T("上一级", "Up"), () => Load(Path.GetDirectoryName(folder) is { Length: > 0 } p ? p : ".", false)));
        filesButton = ButtonOf(T("文件", "Files"), () => Load(folder, false));
        changesButton = ButtonOf(T("变更", "Changes"), () => Load(folder, true));
        changesButton.IsVisible = owner != null;
        var refresh = ButtonOf(T("刷新", "Refresh"), () => Load(folder, changes));
        Place(toolbar, Row(filesButton, changesButton, refresh), 2);
        AutomationProperties.SetAutomationId(changesButton, "workspace.changes");
        AutomationProperties.SetAutomationId(refresh, "workspace.refresh");

        async Task Load(string relative, bool journal)
        {
            if (!Current() || journal && owner == null) return;
            var token = Begin();
            list.ItemsSource = null;
            rows = [];
            folder = relative;
            changes = journal;
            up.IsEnabled = !journal && folder != ".";
            filesButton.Background = journal ? Brushes.Transparent : Tint;
            changesButton.Background = journal ? Tint : Brushes.Transparent;
            crumb.Text = journal ? selected?.Title : relative == "." ? window.Title : relative;
            ToolTip.SetTip(crumb, journal ? selected?.Title : Path.Combine(normalized, relative));
            info.Text = T("正在读取…", "Loading…");
            try
            {
                var current = source ?? await Task.Run(() => new WorkspaceFolder(normalized), token);
                if (!Fresh(token)) return;
                source = current;
                var (items, limited) = await Task.Run(() => journal
                    ? (current.Changes(store, owner!, token), false) : current.List(relative, token), token);
                if (!Fresh(token)) return;
                rows = items;
                list.ItemsSource = rows.Select(item => journal ? item.Relative :
                    Path.GetFileName(item.Relative) + (item.Directory ? "/" : "")).ToList();
                info.Text = limited ? T("仅显示前 5000 项", "First 5,000 items") :
                    rows.Count != 0 ? T($"{rows.Count} 项", $"{rows.Count} items") :
                    journal ? T("本会话暂无文件变更", "No file changes in this conversation") :
                              T("空文件夹", "Empty folder");
            }
            catch (Exception e) when (e is not OutOfMemoryException) { Failure(token); }
        }

        async Task Preview(WorkspaceFolder.Item item)
        {
            if (!Current() || source is not { } current) return;
            var token = Begin();
            label.Text = Path.GetFileName(item.Relative);
            ToolTip.SetTip(label, item.Relative);
            if (item.Directory)
            {
                actions.Children.Add(ButtonOf(T("打开文件夹", "Open Folder"), () =>
                    Fresh(token) ? Load(item.Relative, false) : Task.CompletedTask, true));
                return;
            }
            try
            {
                var doc = await Task.Run(() => current.Preview(item.Relative, token), token);
                if (!Fresh(token)) return;
                info.Text = item.RecordedHash == null ? $"{doc.Bytes.Length:N0} B" :
                    item.RecordedHash != doc.Hash ? T("记录后有修改，正显示当前文件。", "Changed since this entry. Showing the current file.") :
                    item.Kind switch {
                        "create" => T("已创建", "Created"), "download" => T("已下载", "Downloaded"),
                        "patch" => T("已应用补丁", "Patched"), _ => T("已修改", "Modified")
                    };
                if (DocumentFlow.Supports(item.Relative))
                {
                    var contents = await DocumentPreview(current, item.Relative, doc.Hash, token, () => Fresh(token));
                    if (!Fresh(token)) return;
                    view.Content = contents;
                }
                else if (doc.Image)
                {
                    using var imageData = new MemoryStream(doc.Bytes, false);
                    bitmap = new Bitmap(imageData);
                    view.Content = new Image { Source = bitmap, Stretch = Stretch.Uniform };
                }
                else if (doc.Text is { } text)
                {
                    if (text.Length > 32768)
                    {
                        text = text[..32768];
                        info.Text += T(" · 仅预览开头", " · Preview truncated");
                    }
                    view.Content = new ScrollViewer { Content = Plain(text) };
                }
                else view.Content = Text(T("请用已安装的应用查看此文档。", "Open this document in an installed app."));

                async Task Use(bool attach)
                {
                    if (!Fresh(token) || attach && detached) return;
                    actions.IsEnabled = false;
                    try
                    {
                        var bytes = await Task.Run(() => current.Read(item.Relative, WorkspaceFolder.MaxBytes, token), token);
                        if (!Fresh(token)) return;
                        if (!bytes.AsSpan().SequenceEqual(doc.Bytes)) throw new IOException();
                        if (attach)
                        {
                            int existing = attachments.FindIndex(p => WorkspaceFolder.Paths.Equals(p, doc.Path));
                            if (existing < 0) attachments.Add(doc.Path);
                            else attachments[existing] = doc.Path;
                            workspaceAttachments[(draft, doc.Path)] = new(current, item.Relative, doc.Hash);
                            draftVersions.Remove((draft, doc.Path));
                            ScheduleDraft();
                            Refresh();
                            window.Close();
                        }
                        else Process.Start(new ProcessStartInfo(doc.Path) { UseShellExecute = true, Verb = "open" });
                    }
                    catch (Exception e) when (e is not OutOfMemoryException) { Failure(token); }
                    finally { if (Fresh(token)) actions.IsEnabled = true; }
                }
                actions.IsEnabled = true;
                if (doc.External)
                    actions.Children.Add(ButtonOf(T("用默认应用打开", "Open in Default App"), () => Use(false)));
                if (!detached && (doc.Text != null || doc.Image))
                {
                    var attach = ButtonOf(T("添加到本轮", "Attach to Turn"), () => Use(true), true);
                    AutomationProperties.SetAutomationId(attach, "workspace.attach");
                    actions.Children.Add(attach);
                }
            }
            catch (Exception e) when (e is not OutOfMemoryException) { Failure(token); }
        }

        list.SelectionChanged += async (_, _) =>
        {
            int index = list.SelectedIndex;
            if (index >= 0 && index < rows.Count) await Preview(rows[index]);
        };
        async Task Enter()
        {
            int index = list.SelectedIndex;
            if (index >= 0 && index < rows.Count && rows[index].Directory) await Load(rows[index].Relative, false);
        }
        list.DoubleTapped += async (_, _) => await Enter();
        window.KeyDown += async (_, e) =>
        {
            if (e.Key == Key.Escape) { e.Handled = true; window.Close(); }
            else if (e.Key == Key.F5) { e.Handled = true; await Load(folder, changes); }
            else if (e.Key == Key.Enter && list.IsFocused) { e.Handled = true; await Enter(); }
        };
        var ownerWatch = new DispatcherTimer { Interval = TimeSpan.FromMilliseconds(200) };
        ownerWatch.Tick += (_, _) => { if (!Current() && !closed) window.Close(); };
        window.Opened += async (_, _) => { ownerWatch.Start(); await Load(".", false); };
        window.Closed += (_, _) =>
        {
            closed = true;
            ownerWatch.Stop();
            loading?.Cancel();
            loading?.Dispose();
            ClearPreview();
        };
        workspaceBrowser = window;
        try { await window.ShowDialog(browseFrom ?? this); }
        finally { workspaceBrowser = null; }
    }
}
