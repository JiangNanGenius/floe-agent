// SPDX-License-Identifier: MPL-2.0
using Avalonia.Automation;
using Avalonia.Controls.Templates;
using Avalonia.Input;
using Avalonia.VisualTree;
using Avalonia.Media.Imaging;
using System.Diagnostics;
using Floe.Windows.Host;

namespace Floe.Windows;

internal sealed partial class Workbench
{
    // SelectableTextBlock clears its range when focus goes to a toolbar button.
    // Preserve it on this preview only. A new file receives its own control.
    private sealed class FilePreviewText : SelectableTextBlock
    {
        protected override Type StyleKeyOverride => typeof(SelectableTextBlock);

        protected override void OnLostFocus(Avalonia.Interactivity.RoutedEventArgs e)
        {
            int start = SelectionStart, end = SelectionEnd;
            base.OnLostFocus(e);
            if (start == end || SelectionStart != SelectionEnd) return;
            SelectionStart = start;
            SelectionEnd = end;
        }
    }

    private sealed record WorkspaceAttachment(WorkspaceFolder Folder, string Relative, string Hash);
    private readonly Dictionary<(string Draft, string Path), WorkspaceAttachment> workspaceAttachments = [];
    private Grid? workspaceBrowser;
    private Action? refreshBrowserLabel;
    private Func<TextBox?>? pendingOfficeEditor;

    // A modal or a queued theme refresh may finish after a different file opens.
    private void RefocusDocument(TextBox? expected)
    {
        if (expected == null) return;
        Dispatcher.UIThread.Post(() =>
        {
            if (!closing && !Exiting && IsVisible && !OwnedWindows.Any() &&
                expected.IsEffectivelyVisible && expected.IsEffectivelyEnabled &&
                pendingOfficeEditor?.Invoke() == expected) expected.Focus();
        }, DispatcherPriority.Loaded);
    }

    private (TextBox Field, Action Focus, Func<bool> Current)? findInFolder;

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
        string failure = AttachmentFailure;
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

    private async Task<Control> ReadOnlyOffice(WorkspaceFolder folder,string path,string hash,CancellationToken token)
    {
        var preview = await Task.Run(() => DocumentFlow.Open(folder,path,hash,token),token);
        token.ThrowIfCancellationRequested();
        var lines = preview.Fields.Take(128).Select(f => f.Value.Length > 512 ? f.Value[..512]+"…" : f.Value);
        return new ScrollViewer { Content = Plain(preview.Fields.Count == 0
            ? T("没有可预览的正文。","No visible text to preview.")
            : string.Join("\n",lines) + (preview.Fields.Count>128 ? "\n…" : "")) };
    }

    private void ReturnFromFilePreview()
    {
        if (inSpace) { ReturnToTask(); return; }
        CloseFiles();
        FocusComposer();
    }

    // A one-shot list anchor, never a preview, file grant or saved selection.
    private sealed record FolderPosition(string Root, long Stamp, WorkspaceTransfer.Target Directory,
        WorkspaceFolder.Item Item, double Offset, double Top, bool Focus);

    private sealed record FolderListing(WorkspaceFolder Folder, List<WorkspaceFolder.Item> Items,
        bool Limited, WorkspaceTransfer.Target? Identity, WorkspaceTransfer.TerminalPath? Terminal = null);

    private static FolderListing ReadFolderListing(WorkspaceFolder folder, string relative, CancellationToken token)
    {
        var before = WorkspaceTransfer.FolderIdentity(folder,relative);
        var terminalPath = WorkspaceTransfer.TerminalIdentity(folder,before);
        var entries = folder.List(relative,token);
        var identity = before != null && WorkspaceTransfer.FolderIdentity(folder,relative) == before ? before : null;
        if (terminalPath != null && WorkspaceTransfer.TerminalIdentity(folder,identity) != terminalPath)
            terminalPath = null;
        return new(folder, entries.Items, entries.Limited, identity, terminalPath);
    }

    private async Task BrowseWorkspace(string root, bool detached=false, bool showChanges=false,
        FolderListing? initial = null, FolderPosition? resume = null, RecentFile? recent = null)
    {
        if (closing || updating || Exiting || (!detached && OnPage) || blockDocumentExit?.Invoke() == true) return;
        CloseTaskBrowser();
        if (!detached && workspaceBrowser!=null) { HideInspector(); return; }
        if (root.Length==0)
        {
            if (!detached && selected == null)
            {
                if (homeScope is { } home && HomeInspectorCurrent(home)) EmptyHomeFiles(home);
            }
            else if (!detached) await ShowSpace();
            return;
        }
        if (!WorkspaceFolder.LocalName(root,out var normalized)) return;
        bool MatchesProject() => WorkspaceFolder.LocalName(project,out var current) &&
            WorkspaceFolder.Paths.Equals(normalized,current);
        if (detached ? !inSpace || spaceTools || !WorkspaceRoots().Contains(normalized,WorkspaceFolder.Paths) : !MatchesProject()) return;
        CloseFiles();
        string draft=DraftKey, store=db.DirectoryPath;
        string? owner=detached ? null : selected?.Id;
        var originalRun=selected?.Run;
        // Space can browse independently. Only a single preview may return to
        // the same local draft with a completed turn in this exact folder.
        var spaceEditor = input;
        var spaceTask = detached && MatchesProject() && selected is { Outcome: "completed", Run: not null }
            ? selected : null;
        DraftScope? SpaceScope()
        {
            if (spaceTask == null || selected?.Id != spaceTask.Id || selected.Run != originalRun ||
                selected.Outcome != "completed" || input != spaceEditor || project != spaceTask.Root ||
                selected.Root != project || !MatchesProject() || !WorkspaceFolder.Paths.Equals(spaceRoot,normalized))
                return null;
            try
            {
                return WorkspaceRoots().Contains(normalized,WorkspaceFolder.Paths)
                    ? db.InspectorScope(spaceTask,requireCompleted:true) : null;
            }
            catch (Exception e) when (e is not OutOfMemoryException) { return null; }
        }
        var spaceScope = SpaceScope();
        var newDraft = !detached && owner == null ? homeScope : null;
        if (!detached && owner == null && (newDraft == null || !HomeInspectorCurrent(newDraft))) return;
        if (initial != null && (showChanges || newDraft == null || initial.Folder.Version != newDraft.Stamp ||
            !WorkspaceFolder.Paths.Equals(initial.Folder.Root, normalized))) return;
        var originalTask = owner != null && db.MaySaveDraft(owner) ? selected : null;
        var scope = originalTask == null ? null : db.InspectorScope(originalTask);
        if (originalTask != null && scope == null || showChanges && scope == null) return;
        bool Authorized()
        {
            if (newDraft != null) return HomeInspectorCurrent(newDraft);
            if (originalTask == null) return true;
            try { return scope != null && InspectorCurrent(originalTask,scope); }
            catch (Exception e) when (e is not OutOfMemoryException) { return false; }
        }
        bool LocalTask() => !detached && !TemporaryChatActive && owner==selected?.Id && originalRun==selected?.Run &&
            (owner==null || !db.DeviceOrigins(out _).ContainsKey(owner) && !db.WebDraftOwners().Contains(owner));
        bool Editable() => !closing && !updating && !Exiting && !preparing && app.Active==null && app.Pending==null && (detached || LocalTask());
        var grid = GridOf("*", "Auto,*,Auto");
        grid.Margin = new(16);
        workspaceBrowser = grid;
        if (detached) detail.Content=grid; else inspector.Content=grid;
        var header = Place(grid, GridOf("*","Auto,Auto"));
        var toolbar = Place(header, GridOf("Auto,*,Auto"));
        var trail = Place(header, new Border(), 0, 1);
        if (!detached) AttachInspectorReturn(toolbar, HideInspector);
        ResizeStage();
        var crumb = Place(toolbar, Text("", 14, true), 1);
        crumb.Margin = new(8, 0);
        crumb.MaxLines = 2;
        crumb.TextTrimming = TextTrimming.CharacterEllipsis;
        var panes = Place(grid, GridOf("2*,3*"), 0, 1);
        panes.Margin = new(0, 10);
        var listing = Place(panes, GridOf("*", "Auto,*"));
        var folderBar = Place(listing, GridOf("*,Auto"));
        var folderActions = Place(folderBar, IconAction("more", T("文件夹操作","Folder actions"),
            () => Task.CompletedTask), 1);
        folderActions.IsVisible = false;
        AutomationProperties.SetAutomationId(folderActions,"workspace.folderActions");
        var filter = Place(folderBar, new TextBox {
            Watermark = T("筛选当前文件夹", "Filter This Folder"), MaxLength = 256, ClearSelectionOnLostFocus = false,
            Margin = new(0, 0, 0, 8), CornerRadius = new(8), IsVisible = false
        });
        AutomationProperties.SetAutomationId(filter, "workspace.files.filter");
        AutomationProperties.SetName(filter, filter.Watermark);
        var list = Place(listing, new ListBox { Background = PanelColor, BorderThickness = new(0) }, 0, 1);
        var preview = Place(panes, new Grid { RowDefinitions = new("Auto,Auto,*,Auto"), Margin = new(16, 0, 0, 0) }, 1);
        var label = Place(preview, Text("", 14, true));
        label.MaxLines = 2;
        label.TextTrimming = TextTrimming.CharacterEllipsis;
        var version = Place(preview, Text("",13), 0, 1);
        version.IsVisible = false;
        version.Margin = new(0,6,0,0);
        AutomationProperties.SetAutomationId(label,"workspace.filename");
        AutomationProperties.SetAutomationId(version,"workspace.version");
        var view = Place(preview, new ContentControl { Margin = new(0, 8),
            HorizontalContentAlignment = HorizontalAlignment.Stretch,
            VerticalContentAlignment = VerticalAlignment.Stretch }, 0, 2);
        var empty=Caption(T("选择文件以预览","Select a file to preview"));
        empty.HorizontalAlignment=HorizontalAlignment.Center;
        empty.VerticalAlignment=VerticalAlignment.Center;
        var actions = Place(preview, new WrapPanel(), 0, 3);
        var footer = Place(grid, GridOf("*,Auto,Auto","Auto,Auto"), 0, 2);
        var reviewButton = Place(footer, IconAction("attach", T("项目附件","Project Attachments"),
            () => Task.CompletedTask), 1);
        reviewButton.IsVisible = false;
        AutomationProperties.SetAutomationId(reviewButton,"workspace.attachments");
        FileReference? reviewing = null;
        Action? refreshAttachmentAction = null;
        WorkspaceFolder.Item? displayedItem = null;
        bool viewingCopy = false;
        Func<Task>? duplicateFile = null, renameFile = null;
        Func<bool>? textDirty = null;
        var info = Place(footer, Text("", 12));
        info.Foreground = Muted;
        var done = Place(footer, Do(T("关闭", "Close"), () =>
        {
            if (workspaceBrowser != grid || detached || blockDocumentExit?.Invoke() == true) return;
            if ((reviewing != null || stage.Bounds.Width < 760) && fileBack?.Invoke() == true) return;
            HideInspector();
        }), 1);
        done.IsVisible=!detached;
        AutomationProperties.SetAutomationId(done, "workspace.done");
        AutomationProperties.SetAutomationId(list, "workspace.entries");
        AutomationProperties.SetAutomationId(view, "workspace.preview");
        AutomationProperties.SetAutomationId(info, "workspace.status");
        string folder = ".";
        bool changes = false, closed = false;
        WorkspaceFolder? source = null;
        Bitmap? bitmap = null;
        CancellationTokenSource? loading = null;
        Action? probeExternal = null;
        void OnActivation(object? sender, EventArgs e) => probeExternal?.Invoke();
        Activated += OnActivation;
        List<WorkspaceFolder.Item> rows = [];
        List<WorkspaceFolder.Item> snapshot = [];
        bool limited = false, binding = false;
        string applied = "";
        bool Current() => !closed && !Exiting && !closing && !updating && DraftKey == draft && Authorized() &&
            workspaceBrowser==grid && (detached ? inSpace && !spaceTools : !OnPage && MatchesProject());
        CancellationToken Begin()
        {
            reviewButton.Flyout?.Hide();
            reviewing = null;
            loading?.Cancel();
            loading?.Dispose();
            loading = new();
            ClearPreview();
            info.Text = "";
            return loading.Token;
        }
        void ClearPreview()
        {
            displayedItem = null;
            viewingCopy = false;
            duplicateFile = renameFile = null;
            refreshAttachmentAction = null;
            textDirty = null;
            actions.IsVisible = true;
            view.IsEnabled = true;
            probeExternal=null;
            actions.IsEnabled = true;
            actions.Children.Clear();
            label.Text = "";
            version.Text = "";
            version.IsVisible = false;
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

        string ActionName(WorkspaceFolder.Item item) => item.Kind switch
        {
            "create" => T("创建","Created"), "patch" => T("补丁","Patched"),
            "download" => T("下载","Downloaded"), _ => T("修改","Modified")
        };
        string When(WorkspaceFolder.Item item) =>
            item.RecordedAt.ToLocalTime().ToString("yyyy-MM-dd HH:mm:ss",System.Globalization.CultureInfo.InvariantCulture);
        var recordTemplate = new FuncDataTemplate<WorkspaceFolder.Item>((item,_) =>
        {
            var name = Single(item.Relative,14,true);
            ToolTip.SetTip(name,item.Relative);
            var detail = Caption($"{ActionName(item)}  ·  {When(item)}  ·  #{item.Sequence}");
            return new StackPanel { Spacing=4, Margin=new(0,4), Children={name,detail} };
        });
        WorkspaceTransfer.Target? listedFolder = null;
        WorkspaceTransfer.TerminalPath? listedLocation = null;
        Button up = null!, newFolder = null!, filesButton = null!, changesButton = null!, refresh = null!;
        FolderPosition? beforePreview = null;
        bool showing=false, choosing=false;
        Button selectBatch = null!;
        Dictionary<WorkspaceFolder.Item,string> seen = [];
        var checks = new SemaphoreSlim(1,1);
        var bulk = Place(footer, GridOf("*,Auto,Auto"), 0, 1);
        Grid.SetColumnSpan(bulk, 3);
        bulk.IsVisible = false;
        var count = Place(bulk, Single("",12,true));
        var addSlot = Place(bulk, new Border(), 1);
        var cancelBatch = Place(bulk, Do(T("取消","Cancel"), EndBatch), 2);
        selectBatch = Place(footer, Do(T("选择","Select"), () => StartBatch()), 2);
        cancelBatch.Padding = new(6,8);
        AutomationProperties.SetAutomationId(selectBatch,"workspace.select");
        AutomationProperties.SetAutomationId(cancelBatch,"workspace.selection.cancel");
        bool CanChoose()
        {
            if (detached || changes || TemporaryChatActive || DraftUnavailable || preparing || app.Stopping ||
                !compose.IsVisible || !Current() || originalRun != selected?.Run || owner != selected?.Id) return false;
            try { return db.MaySaveDraft(DraftTextKey); }
            catch (Microsoft.Data.Sqlite.SqliteException) { return false; }
        }
        bool CanUsePreview() => !detached ? CanChoose() :
            spaceScope != null && Current() && Editable() && !TemporaryChatActive && !changes &&
            !DraftUnavailable && !app.Stopping && compose.IsVisible && input.IsEnabled && !input.IsReadOnly &&
            SpaceScope() == spaceScope;
        void UpdateReview()
        {
            reviewButton.Flyout?.Hide();
            reviewButton.Flyout = null;
            reviewButton.IsVisible = false;
            if (closed || source is not { } current || !selectBatch.IsVisible) return;
            var refs = ProjectAttachments(current);
            if (refs.Length == 0) return;
            reviewButton.Content = Row(Glyph("attach"),Single(refs.Length.ToString(),12,true));
            Hint(reviewButton,T($"项目附件 · {refs.Length}",$"Project Attachments · {refs.Length}"));
            reviewButton.Flyout = DraftAttachmentMenu(reviewButton,refs,
                () => CanChoose() && !choosing && ProjectAttachments(current).SequenceEqual(refs),
                file => Load(Path.GetDirectoryName(file.Relative) is { Length: > 0 } parent ? parent : ".", false, file));
            reviewButton.IsVisible = true;
        }
        void DraftFilesChanged()
        {
            if (reviewing != null) Back();
            else if (choosing) _ = CheckBatch();
            else
            {
                UpdateReview();
                refreshAttachmentAction?.Invoke();
            }
        }
        if (!detached) refreshDraftReview = DraftFilesChanged;
        WorkspaceFolder.Item[] Chosen() => list.Selection.SelectedIndexes.Order()
            .Where(i => i >= 0 && i < rows.Count).Select(i => rows[i]).ToArray();
        bool StartBatch(bool allVisible = false)
        {
            if (!selectBatch.IsEffectivelyVisible || choosing || blockDocumentExit?.Invoke() == true) return false;
            if (!CanChoose())
            {
                info.Text = T("当前无法添加附件。","Attachments unavailable for this task.");
                return false;
            }
            choosing = true;
            showing = false;
            bulk.IsVisible = true;
            binding = true;
            try
            {
                list.SelectionMode = SelectionMode.Multiple | SelectionMode.Toggle;
                if (allVisible) list.SelectAll();
            }
            finally { binding = false; }
            Adapt();
            _ = CheckBatch();
            return true;
        }
        void EndBatch()
        {
            if (!choosing || closed) return;
            choosing = false;
            Begin();
            bulk.IsVisible = false;
            addSlot.Child = null;
            binding = true;
            try { list.Selection.Clear(); list.SelectionMode = SelectionMode.Single; }
            finally { binding = false; }
            seen = [];
            Adapt();
        }
        async Task CheckBatch()
        {
            var token = Begin();
            addSlot.Child = null;
            var picked = Chosen();
            count.Text = T($"已选 {picked.Length}", $"{picked.Length} selected");
            if (!choosing || source is not { } current || !CanChoose()) return;
            seen = seen.Where(pair => picked.Contains(pair.Key)).ToDictionary();
            if (picked.Length == 0) return;
            if (picked.Any(x => x.Directory))
            { info.Text = T("请只选择文件。","Select files only."); return; }
            if (attachments.Concat(picked.Select(i => Path.Combine(current.Root,i.Relative))).Distinct(WorkspaceFolder.Paths).Count() > BatchFileLimit)
            { info.Text = T("草稿最多可选 8 个附件。","Select up to 8 attachments in total."); return; }
            bool Valid() => !token.IsCancellationRequested && choosing && CanChoose() &&
                applied == (filter.Text ?? "") && picked.SequenceEqual(Chosen());
            var failure = T("请检查文件版本、格式和 8 MB 总大小后重新选择。",
                "Check file versions, types and the 8 MB total, then reselect.");
            try
            {
                var known = new Dictionary<WorkspaceFolder.Item,string>(seen);
                info.Text = T("正在核对…","Checking…");
                await checks.WaitAsync(token);
                try
                {
                    await Task.Run(() =>
                    {
                        long remaining = WorkspaceFolder.MaxBytes;
                        foreach (var item in picked)
                        {
                            token.ThrowIfCancellationRequested();
                            var entry = current.InspectAttachment(item, remaining, known.GetValueOrDefault(item), token);
                            known[item] = entry.Digest;
                            remaining -= entry.Size;
                        }
                    }, token);
                }
                finally { checks.Release(); }
                if (!Valid()) return;
                seen = known;
                info.Text = "";
                var attached = ProjectAttachments(current);
                var removals = attached.Where(f => picked.Any(item => item.Relative == f.Relative)).ToArray();
                bool removing = removals.Length == picked.Length;
                if (removals.Any(f => picked.Any(i => i.Relative == f.Relative && known[i] != f.Digest)))
                {
                    info.Text = T("附件已变更，请先从输入区移除。","Attachment changed. Remove it from the composer first.");
                    return;
                }
                Button add = null!;
                add = ButtonOf(removing ? T("从附件移除","Remove Attachments") :
                    T("添加为附件","Add as Attachments"), async () =>
                {
                    if (addSlot.Child != add || !add.IsEffectivelyEnabled || !add.IsEffectivelyVisible || !Valid() ||
                        blockDocumentExit?.Invoke() == true) return;
                    if (removing)
                    {
                        if (attached.SequenceEqual(ProjectAttachments(current)) && RemoveProjectAttachments(current,removals,info))
                            EndBatch();
                        return;
                    }
                    if (!attached.SequenceEqual(ProjectAttachments(current))) { await CheckBatch(); return; }
                    add.IsEnabled = false;
                    try { await CommitAttachmentBatch(current,picked,known,Valid,token); }
                    catch (Exception e) when (e is not OutOfMemoryException)
                    { if (Fresh(token)) info.Text = failure; }
                    finally { if (Fresh(token)) add.IsEnabled = true; }
                }, true);
                add.Padding = new(6,8);
                AutomationProperties.SetAutomationId(add, removing ? "workspace.selection.remove" : "workspace.selection.attach");
                addSlot.Child = add;
            }
            catch (Exception e) when (e is not OutOfMemoryException)
            { if (Fresh(token)) info.Text = failure; }
        }
        FolderPosition? RememberList()
        {
            if (!Current() || changes || reviewing != null || viewingCopy || choosing || binding ||
                source == null || listedFolder == null || applied.Length != 0 || !string.IsNullOrEmpty(filter.Text)) return null;
            if (!listing.IsVisible) return beforePreview;
            if (list.Scroll is not { } scroll) return null;
            FolderPosition? first = null;
            foreach (var row in list.GetRealizedContainers())
            {
                int index = list.IndexFromContainer(row);
                if (index < 0 || index >= rows.Count || row.TranslatePoint(default,list) is not { } point ||
                    point.Y >= list.Bounds.Height || point.Y + row.Bounds.Height <= 0) continue;
                var anchor = new FolderPosition(normalized,source.Version,listedFolder,rows[index],
                    scroll.Offset.Y,point.Y,index == list.SelectedIndex);
                if (anchor.Focus) return anchor;
                if (first == null || first.Top > point.Y) first = anchor;
            }
            return first;
        }
        if (detached) captureSpaceList = RememberList;

        void RestoreList(FolderPosition position, CancellationToken token, IInputElement? previousFocus, bool reloaded = true)
        {
            int index = rows.IndexOf(position.Item);
            if (index < 0) return;
            var expected = rows;
            bool returnFocus = position.Focus && (detached || previousFocus == null || grid.IsKeyboardFocusWithin);
            var initialOffset = list.Scroll?.Offset.Y ?? 0;
            bool Valid()
            {
                if (!Fresh(token) || !listing.IsVisible || showing || choosing || binding || rows != expected ||
                    listedFolder != position.Directory || source?.Version != position.Stamp ||
                    FocusManager?.GetFocusedElement() is { } now && now != previousFocus) return false;
                try { return SameFolder(); }
                catch (Exception e) when (e is not OutOfMemoryException) { return false; }
            }
            Dispatcher.UIThread.Post(() =>
            {
                if (!Valid() || list.Scroll is not { } scroll || scroll.Offset.Y != initialOffset) return;
                if (!reloaded)
                {
                    // The same list retains its viewport. Only refocus a still visible selection.
                    if (returnFocus && list.SelectedIndex == index && list.ContainerFromIndex(index) is { } visible &&
                        visible.TranslatePoint(default,list) is { } at && at.Y < list.Bounds.Height &&
                        at.Y + visible.Bounds.Height > 0) visible.Focus();
                    return;
                }
                if (position.Focus && list.SelectedIndex != index)
                {
                    binding = true;
                    try { list.SelectedIndex = index; }
                    finally { binding = false; }
                }
                scroll.Offset = new(0,position.Offset);
                if (list.ContainerFromIndex(index) == null) list.ScrollIntoView(index);
                var offset = scroll.Offset;
                Dispatcher.UIThread.Post(() =>
                {
                    if (!Valid() || scroll.Offset != offset || list.ContainerFromIndex(index) is not { } row ||
                        row.TranslatePoint(default,list) is not { } point) return;
                    double top = Math.Clamp(position.Top,returnFocus ? 0 : Math.Min(0,1-row.Bounds.Height),
                        Math.Max(0,list.Bounds.Height-row.Bounds.Height));
                    scroll.Offset = new(0,Math.Max(0,offset.Y + point.Y - top));
                    if (returnFocus && list.SelectedIndex == index) row.Focus();
                },DispatcherPriority.Loaded);
            },DispatcherPriority.Loaded);
        }

        bool Compact() => grid.Bounds.Width<570;
        bool Back()
        {
            if (choosing) { EndBatch(); return true; }
            if (blockDocumentExit?.Invoke() == true) return true;
            if (reviewing != null || viewingCopy)
            {
                showing = false;
                Begin();
                Adapt();
                list.Focus();
                if (list.SelectedIndex >= 0) list.ScrollIntoView(list.SelectedIndex);
                return true;
            }
            if (showing && Compact())
            {
                var position = RememberList();
                showing=false;
                if (position?.Focus != true) list.SelectedIndex=-1;
                var token = Begin();
                Adapt();
                if (position == null) list.Focus();
                else RestoreList(position,token,FocusManager?.GetFocusedElement(),reloaded:false);
                return true;
            }
            return false;
        }
        fileBack=Back;
        string ParentFolder() => Path.GetDirectoryName(folder) is { Length: > 0 } parent ? parent : ".";
        void ShowFolderPath()
        {
            trail.Child = null;
            if (changes || folder == ".") return;
            string from = folder;
            var path = GridOf("Auto,Auto,*");
            var rootLink = Place(path, ButtonOf("", () =>
            {
                if (trail.Child != path || folder != from || changes || !Current() ||
                    FocusManager?.GetFocusedElement() is TextBox editor && TextFlowView.Composing(editor))
                    return Task.CompletedTask;
                if (blockDocumentExit?.Invoke() != true) return Load(".", false);
                // The button may already own pointer focus. Return it to the
                // current document field, never a hidden editor or the composer.
                view.GetVisualDescendants().OfType<TextBox>()
                    .FirstOrDefault(field => field.IsEffectivelyVisible && !field.IsReadOnly)?.Focus();
                return Task.CompletedTask;
            }));
            string name = HistoryProject(normalized);
            var text = Single(name,12,true);
            text.Foreground = Accent;
            text.MaxWidth = 120;
            rootLink.Content = text;
            rootLink.Padding = new(5,7);
            Hint(rootLink, T("返回项目根目录","Go to Project Root") + " · " + name);
            AutomationProperties.SetAutomationId(rootLink,"workspace.root");
            Place(path,Glyph("right",Muted,11),1);
            var relative = Place(path, Single(from,12),2);
            relative.Margin = new(6,0,0,0);
            relative.Foreground = Muted;
            ToolTip.SetTip(relative,from);
            AutomationProperties.SetAutomationId(relative,"workspace.relative");
            trail.Child = path;
        }
        async Task Up()
        {
            if (workspaceBrowser != grid || blockDocumentExit?.Invoke() == true) return;
            if (reviewing != null) { Back(); return; }
            if (!detached && stage.Bounds.Width < 760 && (showing || folder == "."))
            {
                HideInspector(); return;
            }
            if (!(choosing && folder!=".") && Back()) return;
            if (!changes && folder!=".") await Load(ParentFolder(),false);
            else if (!detached) HideInspector();
        }
        up = Place(toolbar, ButtonOf(T("上一级","Up"),Up));
        AutomationProperties.SetAutomationId(up,"workspace.back");
        filesButton = ButtonOf(T("文件", "Files"), () => Load(folder, false));
        changesButton = ButtonOf(T("变更", "Changes"), () => Load(folder, true));
        changesButton.IsVisible = scope != null;
        refresh = ButtonOf(T("刷新", "Refresh"), () => Load(folder, changes));
        bool FolderOwner() => !TemporaryChatActive && (detached || owner == null || originalTask != null);
        MenuFlyout DirectoryMenu(WorkspaceFolder current, WorkspaceTransfer.Target parent, WorkspaceTransfer.TerminalPath? identity)
        {
            var menu = new MenuFlyout();
            CancellationToken? opened = null;
            (long,long)? revision = null;
            int attempt = -1;
            bool consumed = false;
            menu.Opening += (_,_) =>
            {
                opened = loading?.Token;
                attempt = submission;
                try { revision = db.InspectorRevision(); }
                catch (Microsoft.Data.Sqlite.SqliteException) { revision = null; }
            };
            menu.Closed += (_,_) => Dispatcher.UIThread.Post(() =>
            {
                if (folderActions.Flyout == menu && !menu.IsOpen)
                    folderActions.Flyout = DirectoryMenu(current,parent,identity);
            });
            var entry = Item(T("在终端中打开","Open in Terminal"), () =>
            {
                if (consumed || closed || workspaceBrowser != grid || folderActions.Flyout != menu)
                    return Task.CompletedTask;
                consumed = true;
                bool Active() => opened is { } token && Fresh(token) && attempt == submission &&
                    folderActions.Flyout == menu && folderActions.IsEffectivelyVisible && listing.IsVisible &&
                    source == current && listedFolder == parent && folder == parent.Relative &&
                    !changes && !choosing && !binding && reviewing == null && !viewingCopy &&
                    !DraftBusy && !app.Stopping && !transferringWorkspaceFile && Editable() && FolderOwner() &&
                    SameFolder() && db.WebStamp(normalized) == current.Version &&
                    revision != null && revision == db.InspectorRevision();
                try
                {
                    if (identity == null)
                    {
                        info.Text = T("无法确认此本机目录。请刷新或选择其他文件夹。",
                            "Cannot verify this local folder. Refresh or choose another folder.");
                        return Task.CompletedTask;
                    }
                    if (!Active()) throw new IOException();
                    if (blockDocumentExit?.Invoke() == true) return Task.CompletedTask;
                    if (!WorkspaceTransfer.OpenTerminal(current,parent,identity,Active))
                        info.Text = T("无法启动系统命令提示符。请检查它是否可用。",
                            "Could not start Command Prompt. Check that it is available.");
                }
                catch (Exception e) when (e is not OutOfMemoryException)
                {
                    info.Text = T("暂时无法打开终端。请检查项目权限并刷新文件夹。",
                        "Cannot open a terminal here. Check project access and refresh the folder.");
                }
                return Task.CompletedTask;
            });
            AutomationProperties.SetAutomationId(entry,"workspace.openTerminal");
            menu.Items.Add(entry);
            return menu;
        }
        async Task CreateFolder()
        {
            if (transferringWorkspaceFile || source is not { } current || listedFolder is not { } parent ||
                loading == null || !listing.IsVisible || blockDocumentExit?.Invoke()==true) return;
            var token=loading.Token;
            bool Active()
            {
                try
                {
                    return Fresh(token) && Editable() && !changes && !choosing && reviewing == null &&
                        FolderOwner() && (owner == null || db.MaySaveDraft(owner)) && folder == parent.Relative &&
                        listedFolder == parent && (!detached || WorkspaceFolder.Paths.Equals(normalized,spaceRoot) &&
                            WorkspaceRoots().Contains(normalized,WorkspaceFolder.Paths));
                }
                catch (Microsoft.Data.Sqlite.SqliteException) { return false; }
            }
            if (!Active()) return;
            transferringWorkspaceFile=true;
            try
            {
                var result = await FileNameDialog(current,parent,token,Active);
                if (!Active()) return;
                if (result != null) await Load(result,false,keyboard:true);
                else if (listing.IsVisible) list.Focus();
            }
            finally { transferringWorkspaceFile=false; }
        }
        newFolder = IconAction("folderPlus",T("新建文件夹","New Folder"),CreateFolder);
        ToolTip.SetTip(newFolder,T("新建文件夹","New Folder")+"  Ctrl+Shift+N");
        AutomationProperties.SetAutomationId(newFolder,"workspace.newFolder");
        Place(toolbar, Row(filesButton, changesButton, newFolder, refresh), 2);
        void Adapt()
        {
            bool compact=Compact();
            if (!showing) view.Content=empty;
            if (compact && showing && listing.IsVisible) beforePreview = RememberList();
            listing.IsVisible=!compact || !showing;
            if (listing.IsVisible) beforePreview = null;
            preview.IsVisible=!compact || showing;
            preview.Margin=compact ? new(0) : new(16,0,0,0);
            panes.ColumnDefinitions[0].Width=compact ? new GridLength(showing?0:1,GridUnitType.Star) : new GridLength(2,GridUnitType.Star);
            panes.ColumnDefinitions[1].Width=compact ? new GridLength(showing?1:0,GridUnitType.Star) : new GridLength(3,GridUnitType.Star);
            filesButton.IsVisible=scope!=null && (!compact || changes);
            changesButton.IsVisible=scope!=null && (!compact || !changes);
            up.IsEnabled=compact && showing || folder!="." || !detached;
            up.Content=compact && showing || !detached && folder=="." ? T("返回","Back") : T("上一级","Up");
            up.IsVisible=up.IsEnabled;
            ToolTip.SetTip(up, !changes && folder!="." && !showing ? T("上一级","Enclosing Folder") + "  Alt+↑" : null);
            done.IsVisible=!detached && showing && compact;
            selectBatch.IsVisible = !choosing && listing.IsVisible && filter.IsVisible &&
                !detached && !changes && (owner == null || originalTask != null) && !TemporaryChatActive &&
                !DraftUnavailable && compose.IsVisible;
            newFolder.IsVisible = listedFolder != null && listing.IsVisible && !changes && reviewing == null &&
                !choosing && FolderOwner() && filter.IsVisible;
            folderActions.IsVisible = newFolder.IsVisible && folderActions.Flyout != null;
            UpdateReview();
            done.Content=reviewing != null || stage.Bounds.Width < 760 ? T("文件列表","File list") : T("关闭","Close");
            foreach (var button in new[]{up,filesButton,changesButton,refresh}) button.Padding = compact ? new(5,6) : new(10,8);
        }
        grid.SizeChanged+=(_,_)=>Adapt();
        AutomationProperties.SetAutomationId(changesButton, "workspace.changes");
        AutomationProperties.SetAutomationId(refresh, "workspace.refresh");

        // Filter only names from the current bounded listing. A row and its
        // action always refer to the same item, never the old numeric index.
        void ShowRows(string query)
        {
            var next = query.Length == 0 ? snapshot : snapshot.Where(item =>
                Path.GetFileName(item.Relative).Contains(query, StringComparison.OrdinalIgnoreCase)).ToList();
            var retained = choosing ? Chosen().ToHashSet() : null;
            int index = list.SelectedIndex;
            int keep = index >= 0 && index < rows.Count ? next.IndexOf(rows[index]) : -1;
            if (showing && keep < 0)
            {
                if (blockDocumentExit?.Invoke() == true) { filter.Text = applied; return; }
                Begin();
                showing = false;
                Adapt();
            }
            binding = true;
            try
            {
                applied = query;
                rows = next;
                list.ItemsSource = changes ? rows : rows.Select(item =>
                    Path.GetFileName(item.Relative) + (item.Directory ? "/" : "")).ToList();
                if (retained == null) list.SelectedIndex = keep;
                else
                {
                    list.Selection.Clear();
                    for (int i = 0; i < rows.Count; i++)
                        if (retained.Contains(rows[i])) list.Selection.Select(i);
                }
            }
            finally { binding = false; }
            if (choosing) { _ = CheckBatch(); return; }
            if (showing) return;
            info.Text = limited ? T($"前 5000 项中显示 {rows.Count} 项", $"Showing {rows.Count} of the first 5,000 items") :
                rows.Count != 0 ? T($"{rows.Count} 项", rows.Count==1 ? "1 item" : $"{rows.Count} items") :
                changes ? T("本会话暂无文件变更", "No file changes in this conversation") :
                query.Length > 0 ? T("没有匹配的文件", "No Matching Files") : T("空文件夹", "Empty folder");
        }
        filter.TextChanged += (_, _) =>
        {
            if (closed || workspaceBrowser != grid || !filter.IsVisible || changes || binding) return;
            string query = filter.Text ?? "";
            if (query != applied && Current()) ShowRows(query);
        };
        void FocusFilter()
        {
            if (!filter.IsVisible || changes || !Current()) return;
            if (showing && Compact()) Back();
            if (listing.IsVisible) { filter.Focus(); filter.SelectAll(); }
        }

        async Task Load(string relative, bool journal, FileReference? review = null, bool keyboard = false,
            WorkspaceTransfer.VerifiedFile? saved = null, WorkspaceTextEdit.Selection? resumeEdit = null,
            FolderListing? first = null, FolderPosition? position = null)
        {
            if (!Current() || journal && scope == null || blockDocumentExit?.Invoke() == true) return;
            var previousFocus = keyboard || position != null ? FocusManager?.GetFocusedElement() : null;
            EndBatch();
            seen = [];
            var token = Begin();
            findInFolder = journal ? null : (filter, FocusFilter, () => folder == relative && Current());
            canKeepSidePanel = () => originalTask != null && scope != null && source != null && reviewing == null &&
                grid.IsEffectivelyVisible && inspector.Content == grid && changes == journal && folder == relative && SameFolder();
            filter.IsVisible = false;
            string? destination = saved?.Relative ?? review?.Path;
            if (journal || relative != folder || destination != null &&
                !Path.GetFileName(destination).Contains(filter.Text ?? "",StringComparison.OrdinalIgnoreCase)) filter.Clear();
            list.ItemsSource = null;
            snapshot = rows = [];
            folderActions.Flyout?.Hide();
            folderActions.Flyout = null;
            listedFolder = null;
            listedLocation = null;
            folder = relative;
            changes = journal;
            showing=false;
            Adapt();
            filesButton.Background = journal ? Brushes.Transparent : Tint;
            changesButton.Background = journal ? Tint : Brushes.Transparent;
            crumb.Text = journal ? T("变更","Changes") : relative == "." ? HistoryProject(normalized) : Path.GetFileName(relative);
            ShowFolderPath();
            ToolTip.SetTip(crumb, journal ? selected?.Title : Path.Combine(normalized, relative));
            info.Text = T("正在读取…", "Loading…");
            try
            {
                var current = source ?? first?.Folder ?? await Task.Run(() => new WorkspaceFolder(normalized), token);
                if (!Fresh(token)) return;
                source = current;
                if (position != null)
                {
                    bool same = current.Version == position.Stamp && await Task.Run(() =>
                        WorkspaceTransfer.FolderIdentity(current,relative) == position.Directory,token);
                    if (!Fresh(token)) return;
                    if (!WorkspaceRoots().Contains(normalized,WorkspaceFolder.Paths)) { Failure(token); return; }
                    if (!same) { await Load(".",false); return; }
                }
                var result = first ?? await Task.Run(() => journal
                    ? new FolderListing(current, current.Changes(store,owner!,token), false, null)
                    : ReadFolderListing(current, relative, token), token);
                if (!Fresh(token)) return;
                if (position != null && (!WorkspaceRoots().Contains(normalized,WorkspaceFolder.Paths) ||
                    result.Identity != position.Directory)) { Failure(token); return; }
                listedFolder = result.Identity;
                listedLocation = result.Terminal;
                if (OperatingSystem.IsWindows() && listedFolder is { } directory && FolderOwner())
                    folderActions.Flyout = DirectoryMenu(current,directory,result.Terminal);
                (snapshot, limited) = (result.Items, result.Limited);
                list.ItemTemplate = journal ? recordTemplate : null;
                filter.IsVisible = !journal;
                Adapt();
                ShowRows(filter.Text ?? "");
                if (position != null) RestoreList(position,token,previousFocus);
                if (keyboard && listing.IsVisible && (FocusManager?.GetFocusedElement() is not { } focus ||
                    focus == previousFocus)) filter.Focus();
                if (saved == null && (review == null || !CanChoose() || !ProjectAttachments(current).Contains(review))) return;
                int index = rows.FindIndex(i => !i.Directory && i.Relative == (saved?.Relative ?? review?.Relative));
                if (index < 0)
                {
                    info.Text = saved != null ? CopyUnavailable(saved) :
                        T("未找到原附件。","Original attachment not found.");
                    return;
                }
                binding = true;
                try { list.SelectedIndex = index; }
                finally { binding = false; }
                if (saved != null) list.ScrollIntoView(index);
                await Preview(rows[index], review, saved, resumeEdit);
            }
            catch (Exception e) when (e is not OutOfMemoryException)
            {
                Failure(token);
                if (saved != null && Fresh(token)) info.Text = CopyUnavailable(saved);
            }
        }

        string CopyUnavailable(WorkspaceTransfer.VerifiedFile copy) =>
            (copy.Kind == WorkspaceTransfer.ChangeKind.Rename
                ? T("已重命名，未能重新核对 · ","Renamed, but could not verify · ")
                : T("已另存，未能重新核对 · ", "Saved, but could not reopen and verify · ")) + Path.GetFileName(copy.Relative);

        async Task Preview(WorkspaceFolder.Item item, FileReference? review = null,
            WorkspaceTransfer.VerifiedFile? saved = null, WorkspaceTextEdit.Selection? resumeEdit = null,
            WorkspaceTransfer.OpenVersion? original = null)
        {
            if (!Current() || source is not { } current || !rows.Contains(item) ||
                changes != (item.RecordedHash != null)) return;
            var token = Begin();
            reviewing = review;
            displayedItem = item;
            bool fromList = listing.IsKeyboardFocusWithin || review != null;
            showing=true;
            Adapt();
            if (fromList && !listing.IsVisible) up.Focus();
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
                bool recorded = item.RecordedHash != null;
                if (recorded) label.Text += $"\n{ActionName(item)}  ·  {When(item)}";
                bool drawing = !recorded && review == null && WorkspaceTransfer.Drawing(item.Relative);
                WorkspaceFolder.Document? doc;
                WorkspaceTransfer.OpenVersion? previewVersion = null;
                var previewFolder = listedFolder;
                bool trackOriginal = OperatingSystem.IsWindows() && !recorded && review == null &&
                    (drawing || Path.GetExtension(item.Relative).Equals(".pdf",StringComparison.OrdinalIgnoreCase));
                try
                {
                    if (original != null && (!trackOriginal || previewFolder == null)) throw new DocumentFlow.Changed();
                    doc = await Task.Run(() =>
                    {
                        if (trackOriginal && previewFolder != null)
                            return WorkspaceTransfer.PreviewOriginal(current,item.Relative,previewFolder,token,original,out previewVersion);
                        return recorded ? current.PreviewChange(store,owner!,item,token)
                            : current.Preview(item.Relative,token);
                    },token);
                }
                catch (Exception e) when (drawing && saved == null &&
                    e is InvalidDataException or System.Text.DecoderFallbackException)
                {
                    // Binary and large drawings never become a synthetic preview or an attachment.
                    doc = null;
                }
                if (!Fresh(token)) return;

                if (FolderOwner() && !recorded && review == null && !TemporaryChatActive && doc != null)
                {
                    try { db.RememberPreview(current,item.Relative); }
                    catch (Microsoft.Data.Sqlite.SqliteException) { /* Preview remains available. */ }
                }
                string denied = WorkspaceTransfer.PdfPreview(doc)
                    ? T("无法打开此 PDF。请检查访问权限并刷新。","Cannot open this PDF. Check access and refresh.")
                    : T("仅可打开有读写权限的本机项目原件。请检查权限并刷新。",
                        "Only writable local project files can be opened. Check access and refresh.");
                string unverifiable = T("无法核对文件或格式，请刷新后重试。",
                    "Cannot verify the file or its format. Refresh and try again.");
                bool LocalSelection(WorkspaceTransfer.Target parent)
                {
                    try
                    {
                        int i = list.SelectedIndex;
                        return Fresh(token) && FolderOwner() && !app.Stopping && !changes && !choosing && !binding &&
                            !transferringWorkspaceFile && reviewing == null && displayedItem == item && showing &&
                            list.Selection.Count == 1 && i >= 0 && i < rows.Count && rows[i] == item &&
                            applied == (filter.Text ?? "") && source == current && listedFolder == parent &&
                            parent.Relative == folder && SameFolder() && db.RegisteredLabels().ContainsKey(normalized);
                    }
                    catch (Microsoft.Data.Sqlite.SqliteException) { return false; }
                }
                if (original != null && (previewFolder == null || !LocalSelection(previewFolder))) { Failure(token); return; }

                Task ReloadOriginal()
                {
                    if (!Fresh(token)) return Task.CompletedTask;
                    if (previewVersion != null && (previewFolder == null || !LocalSelection(previewFolder)))
                    {
                        info.Text = denied;
                        return Task.CompletedTask;
                    }
                    return Preview(item,original:previewVersion);
                }

                WorkspaceTransfer.OpenVersion? reloadedOffice = null;
                async Task OfferOpen(Func<Task> reload)
                {
                    if (listedFolder is not { } parent || !LocalSelection(parent)) { info.Text = denied; return; }
                    WorkspaceTransfer.OpenVersion expected;
                    try
                    {
                        expected = await Task.Run(() =>
                        {
                            using var pin = new WorkspaceTransfer.OpenPin(current,item.Relative,parent,token,preview:doc);
                            return pin.Version;
                        },token);
                    }
                    catch (Exception e) when (e is not OutOfMemoryException)
                    {
                        if (Fresh(token)) info.Text = e is UnauthorizedAccessException ? denied : unverifiable;
                        return;
                    }
                    if (!Fresh(token)) return;
                    if (!LocalSelection(parent)) { info.Text = denied; return; }
                    if (trackOriginal && (parent != previewFolder || previewVersion == null || !previewVersion.MatchesPreview(expected)))
                    {
                        info.Text = T("原文件已变更，请刷新列表并重新选择。","The original changed. Refresh the list and select it again.");
                        return;
                    }
                    if (drawing && original == null && item.ListedAt != expected.Modified)
                    {
                        info.Text = T("图纸已变更，请刷新文件列表。","Drawing changed. Refresh the file list.");
                        return;
                    }
                    if (original != null)
                        info.Text = T("已重新读取原文件。另存的文件请从列表中选择。",
                            "Reloaded the original. Select any separately saved file from the list.");
                    ActionButton("open",T("用默认应用打开","Open in Default App"),()=>OpenFile(false));
                    if ((drawing || WorkspaceTransfer.PdfPreview(doc)) && WorkspaceTransferShell.OpenChoice.Available(this))
                        ActionButton("openWith",T("打开方式…","Open With…"),()=>OpenFile(true));

                    async Task OpenFile(bool choose)
                    {
                        bool Visible() => !token.IsCancellationRequested && !closed && workspaceBrowser == grid &&
                            grid.IsEffectivelyVisible && actions.IsEffectivelyVisible && displayedItem == item;
                        if (!Visible() || !actions.IsEnabled) return;
                        probeExternal = null;
                        actions.IsEnabled = false;
                        try
                        {
                            if (!LocalSelection(parent) || !Editable()) { info.Text = denied; return; }
                            if (blockDocumentExit?.Invoke() == true) return;
                            if (drawing && !await Confirm(T("打开图纸原件？","Open the original drawing?"),
                                (choose ? T("所选应用可更改此文件。","The selected app can change this file.") :
                                    T("默认应用可更改此文件。","The default app can change this file.")) + "\n" + expected.Path)) return;
                            if (!Visible()) return;
                            if (!LocalSelection(parent) || !Editable()) { info.Text = denied; return; }
                            using var choice = choose ? WorkspaceTransferShell.OpenChoice.Pick(this,expected.Path,
                                T("打开方式","Open With"),
                                T("请选择本次使用的应用。仅列出部分本机应用，不更改默认设置。",
                                  "Choose an app for this file only. Only some local apps are listed. Your default stays the same."),
                                () => Visible() && LocalSelection(parent) && Editable() && blockDocumentExit?.Invoke()!=true) : null;
                            if (choose)
                            {
                                if (choice==null || !Visible()) return;
                                if (!LocalSelection(parent) || !Editable()) { info.Text = denied; return; }
                                if (blockDocumentExit?.Invoke()==true) return;
                            }
                            using var pin = await Task.Run(() =>
                                new WorkspaceTransfer.OpenPin(current,item.Relative,parent,token,reloadedOffice ?? expected,doc),token);
                            if (!Visible()) return;
                            if (!LocalSelection(parent) || !Editable()) { info.Text = denied; return; }
                            if (blockDocumentExit?.Invoke() == true) return;
                            if (choose)
                            {
                                if (choice==null || !choice.Send(() =>
                                {
                                    // The Shell can pump messages while it creates the data object.
                                    if (!Visible() || !WorkspaceTransferShell.OpenChoice.Available(this) ||
                                        !LocalSelection(parent) || !Editable() || blockDocumentExit?.Invoke()==true)
                                        throw new UnauthorizedAccessException();
                                    pin.Verify(current,item.Relative,parent);
                                }))
                                {
                                    if (Visible()) info.Text=T("未能确认打开请求，请检查所选应用。",
                                        "Could not confirm the open request. Check the selected app.");
                                    return;
                                }
                            }
                            else
                            {
                                pin.Verify(current,item.Relative,parent);
                                if (!Program.Smoke)
                                {
                                    using var opened = Process.Start(new ProcessStartInfo(expected.Path)
                                        { UseShellExecute = true, Verb = "open", ErrorDialog = false });
                                }
                            }
                            if (!Visible() || !LocalSelection(parent)) return;
                            if (drawing || WorkspaceTransfer.PdfPreview(doc))
                                info.Text = T("已提交打开请求。返回时将刷新原文件。",
                                    "Open request sent. The original will refresh when you return.");
                            probeExternal = () =>
                            {
                                if (!Visible()) return;
                                probeExternal = null;
                                if (!LocalSelection(parent)) { info.Text = denied; return; }
                                _ = reload();
                            };
                        }
                        catch (System.ComponentModel.Win32Exception e) when (e.NativeErrorCode == 1223) { }
                        catch (System.ComponentModel.Win32Exception e) when (e.NativeErrorCode == 5)
                        {
                            if (Visible()) info.Text = denied;
                        }
                        catch (Exception e) when (choose && e is NotSupportedException or InvalidOperationException
                            or System.Runtime.InteropServices.COMException or System.ComponentModel.Win32Exception)
                        {
                            if (Visible()) info.Text=T("无法使用所选应用或没有可用的本机应用。请检查安装和文件关联。",
                                "No usable local app was found or the app is unavailable. Check the installation and file association.");
                        }
                        catch (System.ComponentModel.Win32Exception)
                        {
                            if (Visible()) info.Text = T("无法打开文件，请检查是否已安装并设置合适的默认应用。",
                                "Could not open the file. Check that a suitable default app is installed and selected.");
                        }
                        catch (Exception e) when (e is not OutOfMemoryException)
                        {
                            if (Visible()) info.Text = e is UnauthorizedAccessException ? denied : unverifiable;
                        }
                        finally { if (!token.IsCancellationRequested && workspaceBrowser == grid) actions.IsEnabled = true; }
                    }
                }

                if (doc == null)
                {
                    view.Content = Text(T("使用本机应用查看图纸。","View the drawing in a local app."));
                    actions.IsEnabled = true;
                    ActionButton("reload",T("重新读取","Reload"),ReloadOriginal);
                    await OfferOpen(ReloadOriginal);
                    return;
                }
                if (saved != null && (saved.Relative != item.Relative || doc.Hash != saved.Sha256))
                    throw new DocumentFlow.Changed();
                if (review != null)
                {
                    if (!CanChoose() || !ProjectAttachments(current).Contains(review) ||
                        review.Stamp != Store.PlanStamp(project) || doc.Hash != review.Digest || !WorkspaceFolder.Paths.Equals(doc.Path,review.Path))
                    {
                        info.Text = T("附件已变更，无法预览原内容。","Attachment changed. Original preview unavailable.");
                        return;
                    }
                    if (doc.Text is { } raw && SensitiveTaskText(raw))
                    {
                        info.Text = T("无法安全预览此附件。","Cannot safely preview this attachment.");
                        return;
                    }
                }
                if (!recorded && (doc.Text != null || doc.Image)) seen[item] = doc.Hash;
                var status = recorded ? version : info;
                version.IsVisible = recorded;
                status.Text = !recorded ? $"{doc.Bytes.Length:N0} B" : item.Matches(doc)
                    ? T("当前文件与记录一致。","Current file matches this entry.")
                    : T("已改动，正在显示当前文件。","Changed since this entry. Showing the current file.");
                SelectableTextBlock? previewText=null;
                DocumentFlow.Preview? office = null;
                Func<Task>? reloadEdits = null;
                if (DocumentFlow.Supports(item.Relative))
                {
                    var originalParent = listedFolder;
                    var originalSelection = selected?.Id;
                    var location = listedLocation;
                    bool SameOwner()
                    {
                        try
                        {
                            return originalParent != null && location != null && listedLocation == location &&
                                LocalSelection(originalParent) && CurrentFile() && !DraftBusy &&
                                selected?.Id == originalSelection && selected?.Run == originalRun &&
                                db.WebStamp(normalized) == current.Version && !TemporaryChatActive &&
                                WorkspaceTransfer.TerminalIdentity(current,originalParent) == location;
                        }
                        catch (Exception e) when (e is not OutOfMemoryException) { return false; }
                    }
                    void ShowEditor(WorkspaceFolder.Document opened, DocumentFlow.Preview parsed,
                        WorkspaceTransfer.OpenVersion? revision)
                    {
                        bool building = true;
                        bool Live() => Fresh(token) && (building || ReferenceEquals(doc,opened));
                        var next = DocumentEditor(current,item.Relative,opened,parsed,
                            location != null ? originalParent : null,token,Live,SameOwner,
                            (latest,fields,id) =>
                            {
                                if (!Live() || !SameOwner() || fields.ReadOnly) throw new DocumentFlow.Changed();
                                ShowEditor(latest,fields,id);
                            },
                            copy => Live() && Editable() && !changes && review == null
                                ? Load(folder,false,saved:new(copy.Relative,copy.Sha256)) : Task.CompletedTask);
                        building = false;
                        if (revision != null && !SameOwner()) throw new DocumentFlow.Changed();
                        view.Content = next.View;
                        doc = opened;
                        office = parsed;
                        reloadEdits = next.Reload;
                        reloadedOffice = revision;
                        if (revision != null)
                        {
                            probeExternal = null;
                            info.Text = T("已重新读取原件。","Original reloaded.");
                        }
                    }
                    if (recorded)
                    {
                        var readOnly = await ReadOnlyOffice(current,item.Relative,doc.Hash,token);
                        if (!Fresh(token)) return;
                        view.Content = readOnly;
                    }
                    else
                    {
                        var initialDoc = doc;
                        DocumentFlow.Preview? parsed = null;
                        try { parsed = await Task.Run(() => DocumentFlow.Open(current,item.Relative,initialDoc.Hash,token),token); }
                        catch (Exception e) when (e is not OutOfMemoryException) { }
                        if (!Fresh(token)) return;
                        if (parsed == null) view.Content = Text(T("无法读取，文件可能已更改、损坏或不受支持。",
                            "Cannot open this file. It may have changed, be damaged or unsupported."));
                        else if (parsed.Fields.Count == 0)
                            view.Content = Text(T("没有可预览的正文。", "No visible text to preview."));
                        else ShowEditor(initialDoc,parsed,null);
                    }
                    if (saved != null && office == null) throw new DocumentFlow.Changed();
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
                        // Do not cut a supplementary character in half at the preview boundary.
                        text = text[..(char.IsHighSurrogate(text[32767]) ? 32767 : 32768)];
                        status.Text += T(" · 仅预览开头", " · Preview truncated");
                    }
                    previewText = new FilePreviewText
                    {
                        Text = text, TextWrapping = TextWrapping.Wrap, FontSize = 15, LineHeight = 23, Foreground = Ink
                    };
                    view.Content = new ScrollViewer { Content = previewText };
                }
                else view.Content = Text(recorded ? T("请在文件中查看。","View this document in Files.") :
                    T("请用已安装的应用查看此文档。", "Open this document in an installed app."));
                if (saved != null)
                {
                    viewingCopy = true;
                    info.Text = (saved.Kind==WorkspaceTransfer.ChangeKind.Rename
                        ? T("已重命名 · ","Renamed · ") : T("已另存并核对 · ", "Saved and verified · ")) +
                        Path.GetFileName(saved.Relative);
                }
                if (review != null)
                {
                    var remove = Do(T("从附件移除","Remove Attachment"), () =>
                    {
                        if (Fresh(token) && reviewing == review && CanChoose() && blockDocumentExit?.Invoke() != true)
                            RemoveProjectAttachments(current,[review],info);
                    });
                    AutomationProperties.SetAutomationId(remove,"workspace.attachment.remove");
                    actions.Children.Add(remove);
                    return;
                }
                if (recorded)
                {
                    var reload = ButtonOf(T("重新读取","Reload"),() => Fresh(token) ? Preview(item) : Task.CompletedTask);
                    AutomationProperties.SetAutomationId(reload,"workspace.reload");
                    actions.Children.Add(reload);
                    return;
                }

                bool HasEdits() => textDirty?.Invoke() == true || documentDrafts.TryGetValue(current,out var drafts) &&
                    drafts.TryGetValue((item.Relative,doc.Hash),out var edits) && edits.Count>0;
                async Task Reload()
                {
                    if (!Fresh(token)) return;
                    if (HasEdits())
                    {
                        info.Text=T("请先另存编辑副本。","Save a copy of your edits first.");
                        return;
                    }
                    await ReloadOriginal();
                }
                async Task UseAttachment(Func<bool> attachmentCurrent, FileReference? remove = null)
                {
                    if (!Fresh(token) || !actions.IsEnabled || !attachmentCurrent()) return;
                    int attempt = submission;
                    var selection = (draftMenuVersion, input.SelectionStart, input.SelectionEnd);
                    actions.IsEnabled = false;
                    try
                    {
                        if (remove == null)
                        {
                            bool SameDraft() => Fresh(token) && attempt == submission && attachmentCurrent() &&
                                selection == (draftMenuVersion, input.SelectionStart, input.SelectionEnd);
                            try
                            {
                                if (await RemainingAttachmentBytes(attachments.ToArray(),SameDraft) is not long left) return;
                                if (doc.Bytes.LongLength > left)
                                {
                                    info.Text = AttachmentFailure;
                                    return;
                                }
                            }
                            catch (IOException) when (SameDraft())
                            {
                                info.Text = AttachmentFailure;
                                return;
                            }
                        }
                        var bytes = await Task.Run(() => current.Read(item.Relative, WorkspaceFolder.MaxBytes, token), token);
                        if (!Fresh(token) || attempt != submission || !attachmentCurrent()) return;
                        if (!bytes.AsSpan().SequenceEqual(doc.Bytes))
                        {
                            info.Text=T("文件已变更，请重新读取。","File changed. Reload before using it.");
                            return;
                        }
                        if (Store.PlanStamp(project) != current.Version ||
                            selection != (draftMenuVersion, input.SelectionStart, input.SelectionEnd)) return;
                        if (remove != null)
                        {
                            if (RemoveProjectAttachments(current,[remove],info))
                                info.Text = T("已从附件移除。","Attachment removed.");
                            return;
                        }
                        if (attachments.Contains(doc.Path,WorkspaceFolder.Paths)) return;
                        attachments.Add(doc.Path);
                        workspaceAttachments[(draft, doc.Path)] = new(current, item.Relative, doc.Hash);
                        draftVersions.Remove((draft, doc.Path));
                        ScheduleDraft();
                        Refresh();
                        ReturnFromFilePreview();
                    }
                    catch (Exception e) when (e is not OutOfMemoryException) { Failure(token); }
                    finally { if (Fresh(token)) actions.IsEnabled = true; }
                }
                bool MayDuplicate() => !TemporaryChatActive && (detached || owner == null || originalTask != null &&
                    db.MaySaveDraft(owner)) && (office != null || !DocumentFlow.Supports(item.Relative));
                bool CurrentFile()
                {
                    int index = list.SelectedIndex;
                    try
                    {
                        return Fresh(token) && Editable() && MayDuplicate() && !changes && !choosing && reviewing == null &&
                            displayedItem == item && list.Selection.Count == 1 && index >= 0 && index < rows.Count &&
                            rows[index] == item && applied == (filter.Text ?? "");
                    }
                    catch (Microsoft.Data.Sqlite.SqliteException) { return false; }
                }
                bool UsedByDraft() => draftReadError || unavailableDrafts.Count!=0 ||
                    attachments.Contains(doc.Path,WorkspaceFolder.Paths) ||
                    homeFiles.Values.Any(files=>files.Contains(doc.Path,WorkspaceFolder.Paths)) ||
                    drafts.Values.Any(d=>d.Files.Contains(doc.Path,WorkspaceFolder.Paths));
                List<UnsentItem>? CheckUnsentAttachments(DraftScope scope)
                {
                    if (UsedByDraft())
                    {
                        info.Text=T("请先检查草稿并移除此附件。","Check drafts and remove this attachment first.");
                        return null;
                    }
                    try
                    {
                        var choices = db.UnsentChoices(scope);
                        foreach (var pending in choices)
                        {
                            if (!db.ReadUnsent(scope,pending).Draft.Files.Any(f=>WorkspaceFolder.Paths.Equals(f.Path,doc.Path)))
                                continue;
                            info.Text=T("未发送的草稿仍在使用此附件。","An unsent draft still uses this attachment.");
                            return null;
                        }
                        return choices;
                    }
                    catch (Exception ex) when (ex is not OutOfMemoryException)
                    {
                        if (Fresh(token)) info.Text=T("无法核对草稿或文件，请刷新。","Cannot verify drafts or file. Reload and retry.");
                        return null;
                    }
                }
                async Task RenameFile()
                {
                    if (!CurrentFile() || !actions.IsEnabled || transferringWorkspaceFile ||
                        listedFolder is not { } parent || blockDocumentExit?.Invoke()==true) return;
                    bool Live()
                    {
                        try
                        {
                            return CurrentFile() && !HasEdits() && !UsedByDraft() && listedFolder==parent &&
                                (!detached || WorkspaceFolder.Paths.Equals(normalized,spaceRoot) &&
                                    WorkspaceRoots().Contains(normalized,WorkspaceFolder.Paths));
                        }
                        catch (Microsoft.Data.Sqlite.SqliteException) { return false; }
                    }
                    transferringWorkspaceFile=true;
                    try
                    {
                        var scope = new DraftScope(current.Root,current.Version);
                        if (CheckUnsentAttachments(scope) == null || !Live()) return;
                        var result=await FileNameDialog(current,parent,token,Live,doc);
                        if (!Live() || result==null) return;
                        await Load(folder,false,saved:new(result,doc.Hash,WorkspaceTransfer.ChangeKind.Rename));
                    }
                    catch (Exception ex) when (ex is not OutOfMemoryException)
                    {
                        if (Fresh(token)) info.Text=T("无法核对草稿或文件，请刷新。","Cannot verify drafts or file. Reload and retry.");
                    }
                    finally { transferringWorkspaceFile=false; }
                }
                async Task Duplicate()
                {
                    if (!CurrentFile() || !actions.IsEnabled || transferringWorkspaceFile || blockDocumentExit?.Invoke() == true) return;
                    bool Ready() => CurrentFile() && !HasEdits();
                    actions.IsEnabled = view.IsEnabled = false;
                    transferringWorkspaceFile = true;
                    info.Text = T("正在制作副本…","Duplicating…");
                    try
                    {
                        var copy = await WorkspaceTransfer.DuplicateAsync(current,item.Relative,doc.Hash,prefs.Chinese,
                            token, () => !token.IsCancellationRequested && Dispatcher.UIThread.Invoke(Ready));
                        if (!Ready())
                        {
                            if (Fresh(token)) info.Text = CopyUnavailable(copy);
                            return;
                        }
                        view.IsEnabled = true;
                        await Load(folder,false,saved:copy);
                    }
                    catch (Exception failure) when (failure is not OutOfMemoryException)
                    {
                        if (!Fresh(token)) return;
                        info.Text = failure switch
                        {
                            DocumentFlow.Changed => T("文件已变更，请重新读取。","File changed. Reload before using it."),
                            DocumentFlow.PublishedUnverified changed =>
                                T("已创建，未能核对 · ","Created but could not verify · ") + Path.GetFileName(changed.Relative),
                            OperationCanceledException => T("已取消。","Cancelled."),
                            _ => T("无法制作副本，请检查文件和权限。","Cannot duplicate. Check the file and permissions.")
                        };
                    }
                    finally
                    {
                        transferringWorkspaceFile = false;
                        if (Fresh(token)) actions.IsEnabled = view.IsEnabled = true;
                    }
                }
                async Task Transfer(bool trash)
                {
                    if (!Fresh(token) || !Editable() || changes || !actions.IsEnabled) return;
                    if (HasEdits() || attachments.Contains(doc.Path,WorkspaceFolder.Paths))
                    {
                        info.Text=T("请先保存修改或移除草稿附件。","Save edits or remove the draft attachment first.");
                        return;
                    }
                    var scope = new DraftScope(current.Root,current.Version);
                    var choices = CheckUnsentAttachments(scope);
                    if (choices == null) return;
                    actions.IsEnabled=false;
                    bool Active()
                    {
                        try
                        {
                            // Saved drafts are inserted or removed, never edited in place.
                            return Fresh(token) && Editable() && !HasEdits() && !UsedByDraft() &&
                                db.UnsentChoices(scope).SequenceEqual(choices);
                        }
                        catch (Microsoft.Data.Sqlite.SqliteException) { return false; }
                    }
                    try
                    {
                        if (await TransferWorkspaceFile(current,item,doc.Hash,trash,token,Active) && Fresh(token))
                            await Load(folder,false);
                    }
                    finally { if (Fresh(token)) actions.IsEnabled=true; }
                }
                Button ActionButton(string id,string title,Func<Task> handler)
                {
                    var button=ButtonOf(title,handler);
                    AutomationProperties.SetAutomationId(button,"workspace."+id);
                    actions.Children.Add(button);
                    return button;
                }
                actions.IsEnabled = true;
                bool CanQuote() => Fresh(token) && Editable() && CanUsePreview() && !DraftBusy &&
                    blockDocumentExit?.Invoke() != true;
                if (office != null && Editable() && CanUsePreview())
                    ActionButton("quote",T("引用正文","Quote Body"), () =>
                        AppendPreviewText(current,item.Relative,doc,
                            () => OfficeExcerpt(Path.GetFileName(doc.Path),office,token),actions,info,CanQuote,token));
                if (doc.External || drawing)
                {
                    if (DocumentFlow.Supports(item.Relative) && office is not { ReadOnly: false })
                        info.Text = T("此文档仅供预览，无法在外部打开原件。",
                            "Preview only. The original cannot be opened externally.");
                    else await OfferOpen(Reload);
                    if (!Fresh(token)) return;
                }
                // Automatic return from an external viewer still uses the non-destructive Reload.
                ActionButton("reload",T("重新读取","Reload"),() =>
                    Fresh(token) && HasEdits() && reloadEdits != null ? reloadEdits() : Reload());
                if (Editable() && CanUsePreview() && previewText != null && !string.IsNullOrEmpty(doc.Text))
                {
                    Task Append(bool quote)
                    {
                        if (!CanQuote()) return Task.CompletedTask;
                        var selection = previewText.SelectedText;
                        string text = string.IsNullOrEmpty(selection) ? doc.Text : selection;
                        if (char.IsLowSurrogate(text[0]) || char.IsHighSurrogate(text[^1]))
                        {
                            info.Text = T("请选择完整字符。","Select complete characters.");
                            return Task.CompletedTask;
                        }
                        if (quote && (text.Length > 32768 || System.Text.Encoding.UTF8.GetByteCount(text) > 32768))
                        {
                            info.Text = T("请选择不超过 32 KB 的正文。","Select up to 32 KB of text.");
                            return Task.CompletedTask;
                        }
                        if (text.Length > 32768)
                        {
                            info.Text = T("请先选取不超过 32,768 个字符。","Select up to 32,768 characters first.");
                            return Task.CompletedTask;
                        }
                        if (quote && text[0] == '\uFEFF' && (string.IsNullOrEmpty(selection) ||
                            Math.Min(previewText.SelectionStart,previewText.SelectionEnd) == 0)) text = text[1..];
                        bool CurrentSelection() => CanQuote() && previewText.SelectedText == selection;
                        return AppendPreviewText(current,item.Relative,doc,
                            () => quote ? SourceQuote(Path.GetFileName(doc.Path),text) : text,
                            actions,info,CurrentSelection,token);
                    }
                    ActionButton("quote",T("引用正文","Quote Body"),()=>Append(true));
                    ActionButton("insert",T("插入文本","Insert text"),()=>Append(false));
                }
                if ((!detached || spaceScope != null) && (doc.Text != null || doc.Image))
                {
                    var slot = new Border();
                    actions.Children.Add(slot);
                    void BindAttachment()
                    {
                        slot.Child = null;
                        if (!Fresh(token) || !CanUsePreview()) return;
                        // Only a reference owned by this draft and this exact preview is
                        // removable here. Picker files stay under the composer's control.
                        var attached = ProjectAttachments(current).FirstOrDefault(f =>
                            f.Relative == item.Relative && WorkspaceFolder.Paths.Equals(f.Path,doc.Path));
                        if (detached && attached != null) return;
                        if (attached == null && attachments.Contains(doc.Path,WorkspaceFolder.Paths)) return;
                        if (attached != null && attached.Digest != doc.Hash)
                        {
                            info.Text = T("附件已变更，请先从输入区移除。","Attachment changed. Remove it from the composer first.");
                            return;
                        }
                        var editor = input;
                        var identity = files.Tag;
                        Button button = null!;
                        bool Live() => slot.Child == button && button.IsEffectivelyVisible &&
                            displayedItem == item && applied == (filter.Text ?? "") && !choosing &&
                            input == editor && files.Tag == identity && CanUsePreview() && !DraftBusy &&
                            !transferringWorkspaceFile && blockDocumentExit?.Invoke() != true;
                        button = ButtonOf(attached == null ? T("添加到本轮","Attach to Turn") :
                            T("从附件移除","Remove Attachment"), () => UseAttachment(Live,attached), attached == null);
                        AutomationProperties.SetAutomationId(button,attached == null ? "workspace.attach" : "workspace.attachment.remove");
                        slot.Child = button;
                    }
                    refreshAttachmentAction = BindAttachment;
                    BindAttachment();
                }
                if (Editable() && !changes)
                {
                    if (listedFolder is { } parent && MayDuplicate() && WorkspaceTextEdit.Supports(doc))
                    {
                        bool Live()
                        {
                            try
                            {
                                return CurrentFile() && listedFolder == parent && folder == parent.Relative &&
                                    (!detached || WorkspaceFolder.Paths.Equals(normalized,spaceRoot) &&
                                        WorkspaceRoots().Contains(normalized,WorkspaceFolder.Paths));
                            }
                            catch (Microsoft.Data.Sqlite.SqliteException) { return false; }
                        }
                        void BeginEdit(WorkspaceTextEdit.Selection? position)
                        {
                            if (!actions.IsEnabled || !Live() || HasEdits()) return;
                            probeExternal = null;
                            textDirty = EditWorkspaceText(view,actions,info,current,parent,item.Relative,
                                doc,token,() => Fresh(token),Live,position,(copy,next) => Load(folder,false,saved:copy,resumeEdit:next));
                        }
                        ActionButton("edit",T("编辑文本","Edit Text"), () =>
                        {
                            if (!transferringWorkspaceFile) BeginEdit(null);
                            return Task.CompletedTask;
                        });
                        // This preview was reopened from the verified copy, never from
                        // the old editor buffer. A normal duplicate stays in preview.
                        if (saved?.Kind == WorkspaceTransfer.ChangeKind.TextCopy && resumeEdit is { } position)
                            BeginEdit(position);
                    }
                    Button? rename=null;
                    if (listedFolder!=null && MayDuplicate())
                    {
                        renameFile=RenameFile;
                        rename=ActionButton("rename",T("重命名","Rename"),RenameFile);
                        ToolTip.SetTip(rename,T("重命名","Rename")+"  F2");
                    }
                    ActionButton("move",T("移动文件","Move file"),()=>Transfer(false));
                    if (MayDuplicate())
                    {
                        duplicateFile = Duplicate;
                        var duplicate = ActionButton("duplicate",T("制作副本","Duplicate"),Duplicate);
                        ToolTip.SetTip(duplicate,T("制作副本","Duplicate") + "  Ctrl+D");
                        if (saved is {Kind: WorkspaceTransfer.ChangeKind.Duplicate or WorkspaceTransfer.ChangeKind.Rename} && FocusManager?.GetFocusedElement() is not TextBox)
                        {
                            // Wait for the newly selected row to be realized. The list itself
                            // need not be focusable, and another pane may already own focus.
                            var pendingFocus = FocusManager?.GetFocusedElement();
                            Dispatcher.UIThread.Post(() =>
                            {
                                if (!Fresh(token) || displayedItem != item || list.SelectedIndex < 0 ||
                                    !duplicate.IsEffectivelyVisible || FocusManager?.GetFocusedElement() is { } now &&
                                    now != pendingFocus) return;
                                if (!listing.IsVisible || list.ContainerFromIndex(list.SelectedIndex)?.Focus() != true)
                                    (saved.Kind==WorkspaceTransfer.ChangeKind.Rename ? rename ?? duplicate : duplicate).Focus();
                            }, DispatcherPriority.Loaded);
                        }
                    }
                    ActionButton("trash",T("移到回收站","Move to Recycle Bin"),()=>Transfer(true));
                }
            }
            catch (Exception e) when (e is not OutOfMemoryException)
            {
                if (!Fresh(token)) return;
                if (saved != null)
                {
                    ClearPreview();
                    info.Text = CopyUnavailable(saved);
                    return;
                }
                if (original != null)
                {
                    ClearPreview();
                    info.Text = T("无法确认原文件。请刷新列表并重新选择。",
                        "Cannot verify the original file. Refresh the list and select it again.");
                    return;
                }
                if (item.RecordedHash == null) { Failure(token); return; }
                ClearPreview();
                label.Text = item.Relative;
                version.IsVisible = true;
                version.Text = e switch
                {
                    FileNotFoundException or DirectoryNotFoundException =>
                        T("当前文件已移走或删除。","The file was moved or deleted."),
                    UnauthorizedAccessException => T("没有权限查看此文件。","Access to this file is restricted."),
                    InvalidDataException => T("记录或版本无法核实，请刷新。","Cannot verify this entry or version. Refresh the list."),
                    _ => T("当前文件不可用，请刷新。","Current file unavailable. Refresh the list.")
                };
                view.Content = null;
            }
        }

        // Only enter attachment selection from the file list. Once in it,
        // let the multi-select ListBox handle its own keyboard shortcuts.
        list.AddHandler(InputElement.KeyDownEvent, (_, e) =>
        {
            if (e.Handled || e.Key != Key.A || e.KeyModifiers != KeyModifiers.Control ||
                !list.IsKeyboardFocusWithin || e.Source is TextBox || choosing || binding ||
                !selectBatch.IsEffectivelyVisible || !Current()) return;
            e.Handled = true;
            if (!transferringWorkspaceFile && rows.Count != 0 && applied == (filter.Text ?? ""))
                StartBatch(allVisible: true);
        }, Avalonia.Interactivity.RoutingStrategies.Tunnel);
        list.AddHandler(InputElement.PointerPressedEvent, (_, e) =>
        {
            if (!choosing && !showing && list.SelectedIndex >= 0 && e.KeyModifiers == KeyModifiers.None &&
                e.GetCurrentPoint(list).Properties.IsLeftButtonPressed && e.Source is Control hit &&
                list.ContainerFromIndex(list.SelectedIndex) is { } row &&
                (hit == row || row.IsVisualAncestorOf(hit))) list.SelectedIndex = -1;
            if (!choosing && selectBatch.IsEffectivelyVisible &&
                (e.KeyModifiers & (KeyModifiers.Control | KeyModifiers.Shift)) != 0 &&
                e.GetCurrentPoint(list).Properties.IsLeftButtonPressed && !StartBatch()) e.Handled = true;
        }, Avalonia.Interactivity.RoutingStrategies.Tunnel);
        if (OperatingSystem.IsWindows() && FolderOwner())
        {
            var locate = new ContextMenu();
            WorkspaceFolder.Item? entry = null;
            WorkspaceFolder.Item? SelectedFile() =>
                !choosing && !changes && !binding && FolderOwner() && SameFolder() && !TemporaryChatActive &&
                list.Selection.Count == 1 && list.SelectedIndex >= 0 && list.SelectedIndex < rows.Count &&
                !rows[list.SelectedIndex].Directory ? rows[list.SelectedIndex] : null;
            var reveal = Item(T("在资源管理器中定位","Show in File Explorer"), () =>
            {
                try
                {
                    if (entry != null && SelectedFile() == entry && source != null && !Program.Smoke)
                        RevealFile(source.ListedFile(entry));
                }
                catch { info.Text = T("无法定位文件，请刷新列表。","Cannot locate the file. Refresh the list."); }
                return Task.CompletedTask;
            });
            locate.Items.Add(reveal);
            locate.Opening += (_,e) => { entry = SelectedFile(); e.Cancel = entry == null; };
            list.ContextMenu = locate;
        }
        list.SelectionChanged += async (_, _) =>
        {
            if (binding || closed) return;
            if (choosing) { await CheckBatch(); return; }
            if (displayedItem != null && blockDocumentExit?.Invoke() == true)
            {
                binding = true;
                try { list.SelectedIndex = rows.IndexOf(displayedItem); }
                finally { binding = false; }
                return;
            }
            int index = list.SelectedIndex;
            if (index >= 0 && index < rows.Count) await Preview(rows[index]);
        };
        async Task Enter()
        {
            int index = list.SelectedIndex;
            if (!choosing && !showing && index >= 0 && index < rows.Count && !rows[index].Directory)
                await Preview(rows[index]);
            else if ((!choosing || list.Selection.Count == 1) && index >= 0 && index < rows.Count && rows[index].Directory) await Load(rows[index].Relative, false);
        }
        list.DoubleTapped += async (_, _) => await Enter();
        filter.AddHandler(InputElement.KeyDownEvent, (_, e) =>
        {
            if (e.Handled || e.Key is not (Key.Down or Key.Enter) || e.KeyModifiers != KeyModifiers.None ||
                !filter.IsFocused || TextFlowView.Composing(filter)) return;
            e.Handled = true;
            if (rows.Count == 0 || applied != (filter.Text ?? "") || !Current()) return;
            list.Focus();
            if (list.SelectedIndex < 0) list.SelectedIndex = 0;
        }, Avalonia.Interactivity.RoutingStrategies.Tunnel);
        // Windows Explorer's parent shortcut is local to this file pane.
        grid.AddHandler(InputElement.KeyDownEvent, async (_,e) =>
        {
            if (e.Handled || e.Key != Key.Up || e.KeyModifiers != KeyModifiers.Alt || !grid.IsKeyboardFocusWithin ||
                changes || folder == "." || !Current() || !filter.IsVisible ||
                e.Source is TextBox editor && TextFlowView.Composing(editor)) return;
            e.Handled = true;
            try { await Load(ParentFolder(),false,keyboard:true); }
            catch (Exception error) when (error is not OutOfMemoryException)
            { if (Current()) info.Text = T("无法打开上一级。","Cannot open the enclosing folder."); }
        }, Avalonia.Interactivity.RoutingStrategies.Tunnel);
        grid.KeyDown += async (_, e) =>
        {
            if (e.Handled || closed || workspaceBrowser != grid ||
                e.Source is TextBox box && TextFlowView.Composing(box)) return;
            if (e.Key == Key.N && e.KeyModifiers == (KeyModifiers.Control | KeyModifiers.Shift) &&
                grid.IsKeyboardFocusWithin && newFolder.IsEffectivelyVisible)
            {
                e.Handled=true;
                await CreateFolder();
                return;
            }
            if (e.Key == Key.F2 && e.KeyModifiers == KeyModifiers.None &&
                grid.IsKeyboardFocusWithin && FocusManager?.GetFocusedElement() is not TextBox &&
                !choosing && renameFile is { } rename)
            {
                e.Handled=true;
                await rename();
                return;
            }
            if (e.Key == Key.D && e.KeyModifiers == KeyModifiers.Control &&
                grid.IsKeyboardFocusWithin && FocusManager?.GetFocusedElement() is not TextBox &&
                !choosing && duplicateFile is { } duplicate)
            {
                e.Handled = true;
                await duplicate();
                return;
            }
            if (e.Key == Key.Escape && listing.IsKeyboardFocusWithin && !string.IsNullOrEmpty(filter.Text))
            {
                e.Handled = true;
                filter.Clear();
                filter.Focus();
                return;
            }
            if (e.Key == Key.F5) { e.Handled = true; await Load(folder, changes); }
            else if (e.Key == Key.Enter && list.IsKeyboardFocusWithin) { e.Handled = true; await Enter(); }
        };
        bool Dirty() => textDirty?.Invoke() == true || source != null && documentDrafts.TryGetValue(source, out var edits) && edits.Count > 0;
        TextBox? Editor() => view.GetVisualDescendants().OfType<TextBox>()
            .FirstOrDefault(box => AutomationProperties.GetAutomationId(box) is "document.value" or "workspace.text.editor");
        bool SameFolder() => Current() && (source == null || source.Version == Store.PlanStamp(normalized)) &&
            (!detached || WorkspaceFolder.Paths.Equals(spaceRoot,normalized) &&
                WorkspaceRoots().Contains(normalized,WorkspaceFolder.Paths));
        pendingOfficeEditor = () => Dirty() && source != null && SameFolder() ? Editor() : null;
        void UpdateLabel()
        {
            if (changes) return;
            if (folder == ".") crumb.Text = HistoryProject(normalized);
            else ShowFolderPath();
        }
        grid.AttachedToVisualTree += (_,_) =>
        {
            if (Dirty() && Current()) UpdateLabel();
        };
        refreshBrowserLabel = () =>
        {
            if (closed || workspaceBrowser != grid) return;
            if (!SameFolder() || reviewing != null && reviewing.Stamp != Store.PlanStamp(project))
            {
                CloseFiles();
                return;
            }
            UpdateLabel();
            if (detached) RenderSpace(false); // Existing pane, new project menu.
        };
        blockDocumentExit = () =>
        {
            if (!Dirty()) return false;
            info.Text = T("请先另存或还原文档修改。", "Save a copy or reset your document edits first.");
            if (Editor() is { IsEffectivelyVisible: true, IsEffectivelyEnabled: true, IsFocused: false } editor)
                editor.Focus();
            return true;
        };
        var accessCheck = new DispatcherTimer {Interval=TimeSpan.FromMilliseconds(500)};
        accessCheck.Tick += (_,_) =>
        {
            if (closed || workspaceBrowser != grid ||
                Authorized() && (reviewing == null || reviewing.Stamp == Store.PlanStamp(project))) return;
            CloseFiles();
            if (!closing && !Exiting) Notice(T("项目已更改或不可用。","Project changed or unavailable."),true);
        };
        if (scope != null || !detached && owner == null) accessCheck.Start();
        disposeBrowser=() =>
        {
            accessCheck.Stop();
            folderActions.Flyout?.Hide();
            folderActions.Flyout = null;
            if (!detached) refreshDraftReview = null;
            reviewButton.Flyout?.Hide();
            reviewButton.Flyout = null;
            findInFolder = null;
            pendingOfficeEditor = null;
            refreshBrowserLabel = null;
            blockDocumentExit = null;
            Activated-=OnActivation;
            closed=true;
            loading?.Cancel();
            loading?.Dispose();
            ClearPreview();
        };
        if (detached && recent != null && WorkspaceFolder.Paths.Equals(recent.Root,normalized))
        {
            var relative = Path.GetDirectoryName(recent.Relative);
            await Load(string.IsNullOrEmpty(relative) ? "." : relative,false);
            if (!Current() || source?.Version != recent.Stamp || changes || showing || choosing) return;
            var index = rows.FindIndex(i => !i.Directory && i.Relative == recent.Relative);
            if (index < 0) info.Text = T("文件已移动或不可用。","The file moved or is unavailable.");
            else { list.ScrollIntoView(index); list.SelectedIndex = index; }
        }
        else if (detached && resume != null && WorkspaceFolder.Paths.Equals(resume.Root,normalized))
            await Load(resume.Directory.Relative,false,position:resume);
        else await Load(".",showChanges,first:initial);
    }
}
