// SPDX-License-Identifier: MPL-2.0
using Avalonia.Automation;
using Avalonia.Input;
using Avalonia.VisualTree;
using Avalonia.Media.Imaging;
using Avalonia.Platform.Storage;

namespace Floe.Windows;

internal sealed partial class Workbench
{
    private CreativePane? creativePane;
    private Control CreateCreativePanel() => (creativePane ??= new CreativePane(this)).View;
    private void CloseCreativePanel()
    {
        creativePane?.Close();
        creativePane = null;
    }

    // Retain selection while switching pages. Only the host owns navigation.
    private sealed class CreativePane
    {
        readonly Workbench w;
        readonly Grid layout = GridOf("*", "Auto,*,Auto");
        readonly WrapPanel tools = new() { Orientation = Orientation.Horizontal };
        readonly ContentControl content = new() { HorizontalContentAlignment = HorizontalAlignment.Stretch,
                                               VerticalContentAlignment = VerticalAlignment.Stretch };
        readonly TextBlock status, heading;
        readonly List<Bitmap> images = [];
        CancellationTokenSource? operation;
        CreativeStorage? storage;
        CreativeStorage.Snapshot? current;
        Canvas? surface;
        bool busy, closed, trash;
        (string? Query, int Start, int End, double Y) libraryPosition, trashPosition;
        Action? rememberList;
        Guid? selectedId;
        // Board edits replace the layer array. Keep references to those immutable layers, never copies of image data.
        readonly List<CreativeLayer[]> undoLayers = [];
        Action? abortDrag;
        string L(string zh, string en) => w.T(zh,en);
        CreativeStorage Library => storage ??= new CreativeStorage(w.db.DirectoryPath);

        internal CreativePane(Workbench owner)
        {
            w = owner;
            layout.Margin = new Thickness(18);
            heading = w.Text("",16,true);
            heading.MaxLines = 1;
            heading.MaxWidth = 176;
            heading.TextTrimming = TextTrimming.CharacterEllipsis;
            heading.Margin = new Thickness(0,0,6,8);
            AutomationProperties.SetAutomationId(heading,"creative.heading");
            status = w.Text("", 13);
            status.Foreground = w.Muted;
            Place(layout, tools);
            Place(layout, content, row: 1);
            Place(layout, status, row: 2);
            layout.AttachedToVisualTree += Attached;
            layout.DetachedFromVisualTree += Detached;
        }

        public Control View => layout;
        internal bool BackToLibrary()
        {
            if (busy) return true;
            if (current == null && !trash) return false;
            _ = Run(trash ? SwitchList : Refresh);
            return true;
        }
        readonly List<Visual> watched = [];
        Window? pendingDialog;
        bool visible;

        void Attached(object? sender, VisualTreeAttachmentEventArgs e)
        {
            if (closed) return;
            watched.Add(layout);
            watched.AddRange(layout.GetVisualAncestors());
            foreach (var ancestor in watched) ancestor.PropertyChanged += VisibilityChanged;
            UpdateVisibility();
        }
        void Detached(object? sender, VisualTreeAttachmentEventArgs e)
        {
            foreach (var ancestor in watched) ancestor.PropertyChanged -= VisibilityChanged;
            watched.Clear();
            Suspend();
        }
        void VisibilityChanged(object? sender, AvaloniaPropertyChangedEventArgs e)
        {
            if (e.Property == Visual.IsVisibleProperty) UpdateVisibility();
        }
        void UpdateVisibility()
        {
            if (closed || watched.Count == 0 || watched.Any(a => !a.IsVisible)) { Suspend(); return; }
            if (visible) return;
            visible = true;
            if (current == null && !busy) _ = Run(Refresh);
            else if (current != null && surface != null && selectedId is Guid id)
            {
                int i = Array.FindIndex(current.Board.Layers, layer => layer.Id == id);
                if (i < 0 || i >= surface.Children.Count) return;
                var tile = surface.Children[i];
                Dispatcher.UIThread.Post(() =>
                {
                    if (visible && !busy && !closed && selectedId == id && tile.IsAttachedToVisualTree())
                        tile.Focus();
                }, DispatcherPriority.Loaded);
            }
        }
        void Suspend()
        {
            visible = false;
            abortDrag?.Invoke();
            operation?.Cancel();
            if (pendingDialog?.IsVisible == true) pendingDialog.Close();
        }
        internal void Close()
        {
            if (closed) return;
            closed = true;
            layout.AttachedToVisualTree -= Attached;
            layout.DetachedFromVisualTree -= Detached;
            foreach (var ancestor in watched) ancestor.PropertyChanged -= VisibilityChanged;
            watched.Clear();
            Suspend();
            ReleaseBoard();
            current = null;
            undoLayers.Clear();
            tools.Children.Clear();
        }

        async Task<T> Ask<T>(Window dialog)
        {
            if (!visible || closed || operation?.IsCancellationRequested == true) throw new OperationCanceledException();
            pendingDialog = dialog;
            try { return await dialog.ShowDialog<T>(w); }
            finally { pendingDialog = null; }
        }

        async Task Run(Func<CancellationToken, Task> work)
        {
            if (closed || busy || !visible) return;
            using var request = new CancellationTokenSource();
            operation = request;
            busy = true;
            abortDrag?.Invoke();
            layout.IsEnabled = false;
            status.Text = L("处理中…","Working…");
            try
            {
                await work(request.Token);
                if (!closed && status.Text == L("处理中…","Working…")) status.Text = "";
            }
            catch (OperationCanceledException) { if (!closed) status.Text = ""; }
            catch (Exception ex)
            {
                if (!closed && visible && !request.IsCancellationRequested)
                {
                    status.Text = ex is InvalidDataException or System.Text.Json.JsonException
                        ? L("格式、尺寸或图层不支持。请选择简单单页画布或较小的 PNG、JPEG。",
                            "Unsupported content or size. Choose a simple one-page canvas or a smaller PNG or JPEG.")
                        : L("未完成。请检查文件、权限或另选新文件名。", "Could not finish. Check the file, permissions or choose a new name.");
                    if (tools.Children.Count == 0) Tool("重试", "Retry", Refresh);
                    if (current != null) Draw();
                }
            }
            finally
            {
                operation = null;
                busy = false;
                if (!closed) layout.IsEnabled = true;
                if (request.IsCancellationRequested && !closed)
                {
                    status.Text = "";
                    if (visible && current == null) _ = Run(Refresh);
                }
            }
        }

        Button Tool(string zh, string en, Func<CancellationToken,Task> action, bool primary = false)
        {
            var button = w.ButtonOf(L(zh,en), () => Run(action), primary);
            button.Margin = new Thickness(0,0,6,8);
            tools.Children.Add(button);
            return button;
        }

        void ReleaseBoard()
        {
            abortDrag?.Invoke();
            if (!closed) rememberList?.Invoke();
            rememberList = null;
            surface = null;
            content.Content = null;
            foreach (var bitmap in images) bitmap.Dispose();
            images.Clear();
        }

        async Task SwitchList(CancellationToken token)
        {
            trash = !trash;
            try { await Refresh(token); } catch { trash = !trash; throw; }
        }

        void ClearEditor()
        {
            current = null;
            undoLayers.Clear();
            selectedId = null;
            ReleaseBoard();
            tools.Children.Clear();
        }

        async Task Refresh(CancellationToken ct)
        {
            var result = await Task.Run(() => Library.List(ct), ct);
            ct.ThrowIfCancellationRequested();
            ClearEditor();
            var shortcuts = new StackPanel { Spacing=8 };
            if (!trash)
            {
                shortcuts.Children.Add(w.Caption(L("快速操作","Quick actions")));
                var create=w.Nav("creative",L("新建画布","New canvas"), () => Run(token =>
                    Prompt(L("新建画布","New canvas"), "", false, null, token, CreativeBoard.Create)));
                create.Background=w.PanelColor;
                shortcuts.Children.Add(create);
                Tool("导入画布","Import canvas", token => Import(true,token));
            }
            Tool(trash ? "画布列表" : "最近删除", trash ? "Canvases" : "Recently deleted", SwitchList);
            var deleted = trash;
            var position = deleted ? trashPosition : libraryPosition;
            var filter=new TextBox { Watermark=L("查找画布","Find canvases"),CornerRadius=new(8),Width=200,
                Margin=new(0,0,6,8), ClearSelectionOnLostFocus=false, Text=position.Query,
                SelectionStart=position.Start, SelectionEnd=position.End };
            AutomationProperties.SetName(filter,filter.Watermark);
            AutomationProperties.SetAutomationId(filter,"creative.search");
            tools.Children.Insert(0,filter);
            var list = new StackPanel { Spacing = 8 };
            // Keep the same number across search, deletion and restoration, even when dates match.
            var numbers = new Dictionary<(Guid, bool),string>();
            foreach (var group in result.Entries.GroupBy(e => e.Name, StringComparer.OrdinalIgnoreCase))
            {
                int count = group.Count(), index = 0;
                if (count < 2) continue;
                foreach (var row in group.OrderBy(e => e.Id).ThenBy(e => e.Deleted))
                    numbers[(row.Id,row.Deleted)] = $"{++index}/{count} · ";
            }
            var viewer = new ScrollViewer { Content = shortcuts };
            static bool Matches(CreativeStorage.Entry item, string query) =>
                item.Name.Contains(query,StringComparison.OrdinalIgnoreCase) ||
                item.Text.Contains(query,StringComparison.OrdinalIgnoreCase);
            var entries = result.Entries.Where(e => e.Deleted == trash).ToList();
            foreach (var entry in entries)
            {
                var line = GridOf("*,Auto");
                var card = w.Box(line, w.Tint, 8);
                // Check the live query too. TextChanged may not have updated the row yet.
                bool Listed() => visible && !closed && !w.Exiting && current == null && entry.Deleted == trash &&
                    content.Content == viewer && card.IsVisible && Matches(entry,filter.Text?.Trim() ?? "");
                var label = w.Text(entry.Name, 15, true);
                label.TextTrimming = TextTrimming.CharacterEllipsis;
                label.MaxLines = 2;
                var number = numbers.GetValueOrDefault((entry.Id,entry.Deleted));
                var modified = number + entry.Updated.ToLocalTime().ToString("g");
                var date = w.Text(modified,12);
                date.Foreground = w.Muted;
                var info = new StackPanel { Spacing = 3, Children = { label, date } };
                var caption = number == null ? entry.Name : $"{entry.Name} · {modified}";
                if (trash) Place(line,info);
                else
                {
                    var open = w.ButtonOf(entry.Name, () => !Listed() ? Task.CompletedTask : Run(async token =>
                    {
                        var snapshot = await Task.Run(() => Library.Open(entry,token),token);
                        token.ThrowIfCancellationRequested();
                        if (Listed()) Edit(snapshot);
                    }));
                    open.Content = info;
                    open.HorizontalAlignment = HorizontalAlignment.Stretch;
                    open.HorizontalContentAlignment = HorizontalAlignment.Left;
                    AutomationProperties.SetName(open, caption);
                    Place(line, open);
                }
                bool CurrentRow() => Listed() && line.IsAttachedToVisualTree() && line.IsEffectivelyVisible;
                var verb = trash ? L("恢复","Restore") : L("删除","Delete");
                var action = w.ButtonOf(verb, () => Run(token =>
                    ChangeTrash(caption,entry.Deleted,CurrentRow,
                        () => Library.ToggleTrash(entry,token),token)));
                AutomationProperties.SetName(action,$"{verb} · {caption}");
                Place(line,action,1);
                list.Children.Add(card);
            }
            if (list.Children.Count == 0)
                list.Children.Add(w.Text(trash ? L("没有已删除的画布","No deleted canvases") : L("暂无画布","No canvases yet")));
            if (entries.Count>0)
            {
                var noMatch=w.Text(L("无匹配结果","No matches"));
                noMatch.IsVisible=false;
                list.Children.Add(noMatch);
                void ApplyFilter()
                {
                    var query=filter.Text?.Trim()??"";
                    for (int i=0;i<entries.Count;i++)
                        list.Children[i].IsVisible=Matches(entries[i],query);
                    noMatch.IsVisible=!list.Children.Take(entries.Count).Any(row=>row.IsVisible);
                }
                filter.TextChanged+=(_,_)=>ApplyFilter();
                ApplyFilter();
            }
            shortcuts.Children.Add(w.Caption(trash ? L("最近删除","Recently deleted") : L("画布","Canvases")));
            shortcuts.Children.Add(list);
            // Bind the bookmark to the list being left, even when SwitchList has changed trash.
            rememberList = () =>
            {
                var bookmark = (filter.Text, filter.SelectionStart, filter.SelectionEnd, viewer.Offset.Y);
                if (deleted) trashPosition = bookmark;
                else libraryPosition = bookmark;
            };
            void RestoreScroll(object? sender, Avalonia.Interactivity.RoutedEventArgs args)
            {
                viewer.Loaded -= RestoreScroll;
                if (visible && !closed && content.Content == viewer && viewer.Offset.Y == 0 && filter.Text == position.Query)
                    viewer.Offset = new(0, Math.Min(position.Y, viewer.ScrollBarMaximum.Y));
            }
            if (position.Y > 0) viewer.Loaded += RestoreScroll;
            content.Content = viewer;
            status.Text = result.Failed > 0 ? L("部分画布无法读取，原件已保留。","Some canvases could not be read. Originals were kept.") : "";
        }

        async Task ChangeTrash(string name, bool restoring, Func<bool> currentTarget, Action move, CancellationToken token)
        {
            bool Valid() => visible && !closed && !w.Exiting && !token.IsCancellationRequested && currentTarget();
            if (!Valid()) return;
            if (!restoring)
            {
                var dialog = w.ConfirmationWindow(L("移到最近删除？","Move to Recently Deleted?"),name);
                dialog.KeyDown += (_,e) =>
                {
                    if (!e.Handled && e.Key == Key.Escape) { e.Handled = true; dialog.Close(false); }
                };
                if (!await Ask<bool>(dialog) || !Valid()) return;
            }
            await Task.Run(move,token);
            // A moved canvas is no longer writable, even if reloading the list fails.
            if (closed) return;
            if (current != null) ClearEditor();
            token.ThrowIfCancellationRequested();
            await Refresh(token);
        }

        async Task Prompt(string title, string initial, bool multiline, CreativeStorage.Snapshot? owner,
                          CancellationToken token, Func<string, CreativeBoard?> change, bool preserveSpacing = false, bool layerTitle = false)
        {
            if (!ReferenceEquals(owner,current) || token.IsCancellationRequested) return;
            var field = new TextBox { Text = initial, AcceptsReturn = multiline, MaxLength = multiline ? 2048 : 0,
                ClearSelectionOnLostFocus = false, TextWrapping = TextWrapping.Wrap, MinHeight = multiline ? 116 : 36, MaxHeight = 240 };
            AutomationProperties.SetName(field,title);
            var form = new StackPanel { Spacing = 14 };
            form.Children.Add(field);
            var error = w.Text("",13);
            error.TextWrapping = TextWrapping.Wrap;
            error.IsVisible = false;
            AutomationProperties.SetAutomationId(error,"creative.save.error");
            form.Children.Add(error);
            var editor = w.Dialog(title,form,430,multiline ? 310 : 230);
            bool saving = false;
            bool Open() => visible && !closed && !w.Exiting && !token.IsCancellationRequested &&
                pendingDialog == editor && editor.IsVisible;
            var cancel = w.Do(L("取消","Cancel"), () => { if (!saving) editor.Close(); });
            cancel.IsCancel = true;
            Button save = null!;
            save = w.ButtonOf(L("保存","Save"), Commit, true);
            save.IsDefault = !multiline;
            save.IsEnabled = !string.IsNullOrWhiteSpace(initial);
            string? saveFailure = null;
            bool ValidName(string name)
            {
                if (layerTitle) return name.Length is > 0 and <= 200 && !name.Any(char.IsControl);
                try { CreativeBoard.CheckName(name); return true; }
                catch (InvalidDataException) { return false; }
            }
            field.TextChanged += (_,_) =>
            {
                save.IsEnabled = !saving && ReferenceEquals(owner,current) && !string.IsNullOrWhiteSpace(field.Text);
                if (multiline || !save.IsEnabled || !error.IsVisible || !Open() || TextFlowView.Composing(field) ||
                    !ValidName(field.Text!.Trim())) return;
                // Correcting a name cannot resolve a failed write or a version conflict.
                error.Text = saveFailure ?? "";
                error.IsVisible = saveFailure != null;
            };
            form.Children.Add(Row(cancel,save));
            editor.Opened += (_,_) => { field.Focus(); field.SelectAll(); };
            editor.Closing += (_,e) => { if (saving && Open()) e.Cancel = true; };
            await Ask<bool>(editor);

            async Task Commit()
            {
                if (saving || !Open() || !ReferenceEquals(owner,current) || TextFlowView.Composing(field) ||
                    string.IsNullOrWhiteSpace(field.Text)) return;
                var value = preserveSpacing ? field.Text : field.Text.Trim();
                if (!multiline && !ValidName(value))
                {
                    int limit = layerTitle ? 200 : 100;
                    error.Text = value.Length > limit
                        ? L($"名称最多 {limit} 位，部分符号占两位。", $"Use up to {limit} characters. Some symbols count as two.")
                        : L("请输入单行名称。", "Use a single line for the name.");
                    error.IsVisible = true;
                    field.Focus();
                    return;
                }
                saving = true;
                field.IsReadOnly = true;
                save.IsEnabled = cancel.IsEnabled = false;
                error.IsVisible = false;
                try
                {
                    var board = change(value);
                    if (board != null) await Save(board,token);
                }
                catch (Exception ex) when (ex is not OutOfMemoryException)
                {
                    if (!Open()) return;
                    if (!ReferenceEquals(owner,current))
                    {
                        cancel.IsEnabled = true;
                        error.Text = L("画布已更新，请重新打开。","Canvas updated. Reopen it to see the changes.");
                        error.IsVisible = true;
                        return;
                    }
                    field.IsReadOnly = false;
                    save.IsEnabled = cancel.IsEnabled = true;
                    error.Text = saveFailure = ex is InvalidDataException
                        ? L("无法保存，请检查输入或图层数量。","Check the input or layer count and try again.")
                        : L("保存失败。请检查画布版本和写入权限。","Couldn’t save. Check the canvas version and write access.");
                    error.IsVisible = true;
                    field.Focus();
                    return;
                }
                finally { saving = false; }
                if (Open()) editor.Close(true);
            }
        }

        internal bool CanUndo => visible && !closed && !busy && abortDrag == null && current != null && undoLayers.Count > 0;

        internal async Task Undo(CreativeStorage.Snapshot? expected = null)
        {
            if (!CanUndo || current is not { } owner || expected != null && !ReferenceEquals(expected, owner)) return;
            var previous = owner.Board with { Layers = undoLayers[^1] };
            await Run(token => Save(previous, token, undoing: true));
            if (selectedId is Guid id && w.FocusManager?.GetFocusedElement() == null) FocusLayer(id);
        }

        // In addition to the open board, retain at most one archive's worth of
        // removed image bytes. Adjacent edits normally share the same buffers.
        void TrimRemovedImages(CreativeBoard board)
        {
            var seen = new HashSet<byte[]>();
            foreach (var layer in board.Layers)
                if (layer.Picture is { } bytes) seen.Add(bytes);
            int remaining = CreativeStorage.MaxBytes;
            for (int i = undoLayers.Count - 1; i >= 0; i--)
                foreach (var layer in undoLayers[i])
                    if (layer.Picture is { } image && seen.Add(image) && (remaining -= image.Length) < 0)
                    {
                        undoLayers.RemoveRange(0, i + 1);
                        return;
                    }
        }

        async Task Save(CreativeBoard board, CancellationToken ct, bool undoing = false)
        {
            ct.ThrowIfCancellationRequested();
            var owner = current;
            var snapshot = await Task.Run(() => Library.Save(board, owner?.Hash, ct),ct);
            if (closed || w.Exiting || !ReferenceEquals(owner, current)) return;
            // Save has already committed. Keep the retained editor and its undo history
            // on that version, even if the page was hidden before this continuation ran.
            if (owner == null || owner.Board.Id != board.Id || owner.Board.Document != board.Document)
            {
                // A cancelled creation or import must not enter another canvas.
                ct.ThrowIfCancellationRequested();
                undoLayers.Clear();
            }
            else if (undoing)
                undoLayers.RemoveAt(undoLayers.Count - 1);
            else if (!owner.Board.Layers.SequenceEqual(board.Layers))
            {
                if (undoLayers.Count == 100) undoLayers.RemoveAt(0);
                undoLayers.Add(owner.Board.Layers);
                if (board.Layers.Length < owner.Board.Layers.Length) TrimRemovedImages(board);
            }
            if (selectedId is Guid id && !board.Layers.Any(layer => layer.Id == id)) selectedId = null;
            Edit(snapshot);
            if (!ct.IsCancellationRequested) status.Text = L("已保存","Saved");
        }

        async Task Import(bool canvas,CancellationToken ct)
        {
            var files = await w.StorageProvider.OpenFilePickerAsync(new()
            {
                AllowMultiple = false,
                FileTypeFilter = [new FilePickerFileType(canvas ? "Floe Canvas" : "PNG / JPEG")
                    { Patterns = canvas ? ["*.floeCanvas"] : ["*.png","*.jpg","*.jpeg"] }]
            });
            ct.ThrowIfCancellationRequested();
            if (files.Count == 0) return;
            string path = files.Single().TryGetLocalPath() ?? throw new InvalidDataException();
            await ImportFile(canvas,path,ct);
        }

        internal async Task ImportFile(bool canvas,string path,CancellationToken ct)
        {
            var original = current?.Board;
            var (updated,basic) = await Task.Run(() =>
            {
                var bytes = CreativeStorage.Read(path,ct);
                if (!canvas) return (original!.Add("", bytes),false);
                if (!Path.GetExtension(path).Equals(".floeCanvas",StringComparison.OrdinalIgnoreCase)) throw new InvalidDataException();
                try
                {
                    var import = CreativeArchive.Inspect(bytes,ct);
                    return (import.Board with { Id = Guid.NewGuid(), Document = Guid.NewGuid() }, import.BasicCopy);
                }
                catch (Exception ex) when (ex is not OperationCanceledException) { throw new InvalidDataException(); }
            },ct);
            ct.ThrowIfCancellationRequested();
            if (basic)
            {
                var action = L("另存基础副本", "Save basic copy");
                var panel = new StackPanel { Spacing = 16 };
                var message = w.Text(L("仅复制文字和图片，排版可能变化。原件保留，不带入编辑历史和同步设置。",
                    "Copy text and images only. Layout may change. The original stays intact. History and sync settings are excluded."));
                message.TextWrapping = TextWrapping.Wrap;
                panel.Children.Add(message);
                var confirm = w.Dialog(action,panel,450,245);
                var cancel = w.Do(L("取消","Cancel"), () => confirm.Close(false));
                cancel.IsCancel = true;
                panel.Children.Add(Row(cancel,w.Do(action, () => confirm.Close(true),true)));
                if (!await Ask<bool>(confirm)) return;
            }
            ct.ThrowIfCancellationRequested();
            if (original != current?.Board) return;
            await Save(updated,ct);
        }

        void Edit(CreativeStorage.Snapshot snapshot)
        {
            current = snapshot;
            var board = snapshot.Board;
            tools.Children.Clear();
            Tool("‹ 画布列表","‹ Canvases",Refresh);
            UpdateHeading(board);
            tools.Children.Add(heading);
            Tool("添加文字","Add text", token => Prompt(L("添加文字","Add text"),"",true,snapshot,token,
                text => board.Add(text)),true);
            Tool("添加图片","Add image",token => Import(false,token));
            var undo = w.ButtonOf(L("撤销","Undo"), () => Undo(snapshot));
            undo.IsEnabled = undoLayers.Count > 0;
            undo.Margin = new Thickness(0,0,6,8);
            ToolTip.SetTip(undo, L("撤销 (Ctrl+Z)","Undo (Ctrl+Z)"));
            tools.Children.Add(undo);
            var actions = w.IconAction("more",L("画布操作","Canvas Actions"),() => Task.CompletedTask);
            AutomationProperties.SetAutomationId(actions,"creative.actions");
            bool ActiveBoard() => ReferenceEquals(current,snapshot) && abortDrag == null &&
                actions.IsAttachedToVisualTree() && actions.IsEffectivelyVisible;
            MenuItem Command(string zh, string en, Func<CancellationToken,Task> invoke)
            {
                return w.Item(L(zh,en), () =>
                {
                    if (!ActiveBoard() || w.Exiting) return Task.CompletedTask;
                    actions.Flyout?.Hide();
                    return Run(token => ActiveBoard() ? invoke(token) : Task.CompletedTask);
                });
            }
            var png = Command("导出图片…","Export PNG…",token => Export(false,token));
            png.IsEnabled = board.Layers.Length > 0;
            tools.Children.Add(Menu(actions,
                Command("重命名画布","Rename Canvas",token => Prompt(L("重命名画布","Rename Canvas"),board.Name,false,
                    snapshot,token,name => board with { Name = CreativeBoard.CheckName(name) })),
                Command("导出画布…","Export Canvas…",token => Export(true,token)),
                png,
                Command("移到最近删除","Move to Recently Deleted",token =>
                    ChangeTrash(board.Name,false,ActiveBoard,() => Library.MoveToTrash(snapshot,token),token))));
            Draw();
        }

        // Keep display titles outside the canvas bitmap and the layer's content.
        void UpdateHeading(CreativeBoard board)
        {
            var title = board.Layers.FirstOrDefault(item => item.Id == selectedId)?.Title;
            heading.Text = string.IsNullOrWhiteSpace(title) ? board.Name : $"{board.Name} · {title}";
            ToolTip.SetTip(heading,heading.Text);
        }

        void Draw()
        {
            ReleaseBoard();
            var board = current!.Board;
            var canvas = new Canvas { Width = CreativeBoard.Width, Height = CreativeBoard.Height,
                Background = Brushes.White, ClipToBounds = true };
            surface = canvas;
            foreach (var layer in board.Layers)
            {
                Control body;
                if (layer.Picture is byte[] data)
                {
                    using var stream = new MemoryStream(data,false);
                    var image = new Bitmap(stream);
                    images.Add(image);
                    body = new Image { Source = image, Stretch = Stretch.Uniform };
                }
                else body = new TextBlock { Text = layer.Text, FontSize = 28, TextWrapping = TextWrapping.Wrap,
                    Foreground = Brushes.Black, VerticalAlignment = VerticalAlignment.Top };
                var tile = new Border { Child = body, Background = Brushes.Transparent, Width = layer.Width,
                    Height = layer.Height, ClipToBounds = true, Focusable = true };
                AutomationProperties.SetName(tile, layer.Picture == null ? layer.Text : L("图片","Image"));
                Canvas.SetLeft(tile,layer.X);
                Canvas.SetTop(tile,layer.Y);
                canvas.Children.Add(tile);
                Wire(tile,layer,canvas);
            }
            content.Content = new Border { Background = w.Edge, Padding = new Thickness(2),
                Child = new Viewbox { Stretch = Stretch.Uniform, Child = canvas } };
        }

        void FocusLayer(Guid id)
        {
            if (!visible || closed || busy || surface == null || current == null || selectedId != id) return;
            int index = Array.FindIndex(current.Board.Layers,l => l.Id == id);
            if (index >= 0 && index < surface.Children.Count) surface.Children[index].Focus();
        }

        void Wire(Border tile,CreativeLayer layer,Canvas canvas)
        {
            // Keyboard navigation can change the active layer without moving or editing it.
            tile.GotFocus += (_,e) =>
            {
                if (e.Source == tile && visible && !closed && !busy && current != null && canvas == surface)
                {
                    selectedId = layer.Id;
                    UpdateHeading(current.Board);
                }
            };
            void Refocus() => FocusLayer(layer.Id);
            void ResumeMove(CreativeBoard board, bool hadFocus)
            {
                if (hadFocus && !w.Exiting && current?.Board.Id == board.Id &&
                    current.Board.Document == board.Document && w.FocusManager?.GetFocusedElement() == null)
                    Refocus();
            }
            Task EditText() => EditLayer(false);
            async Task EditLayer(bool rename)
            {
                if (busy || !visible || closed || current is not { } snapshot || canvas != surface ||
                    (rename ? abortDrag != null : layer.Picture != null) ||
                    !snapshot.Board.Layers.Any(item => ReferenceEquals(item, layer))) return;
                selectedId = layer.Id;
                UpdateHeading(snapshot.Board);
                var label = rename ? L("重命名","Rename") : L("编辑文字","Edit text");
                var initial = rename ? layer.Title ?? "" : layer.Text;
                await Run(token => Prompt(label,initial,!rename,snapshot,token,text =>
                {
                    if (canvas != surface || selectedId != layer.Id) throw new InvalidOperationException();
                    if (text == initial) return null;
                    var replacement = rename ? layer with { Title = text } : layer with { Text = text };
                    var layers = snapshot.Board.Layers.Select(item =>
                        item.Id == layer.Id ? replacement : item).ToArray();
                    return snapshot.Board with { Layers = layers };
                }, preserveSpacing: !rename, layerTitle: rename));
                Refocus();
            }
            async Task RemoveLayer()
            {
                if (busy || !visible || closed || abortDrag != null || current is not { } snapshot ||
                    canvas != surface || !snapshot.Board.Layers.Any(item => ReferenceEquals(item, layer))) return;
                var remaining = snapshot.Board.Layers.Where(item => item.Id != layer.Id).ToArray();
                if (remaining.Length != snapshot.Board.Layers.Length - 1) return;
                await Run(token => Save(snapshot.Board with { Layers = remaining }, token));
            }
            var menu = new ContextMenu();
            if (layer.Picture == null)
            {
                menu.Items.Add(w.Item(L("编辑文字","Edit text"), EditText));
                ToolTip.SetTip(tile,L("编辑文字 (F2)","Edit text (F2)"));
                tile.DoubleTapped += async (_,e) => { e.Handled = true; await EditText(); };
            }
            if (!string.IsNullOrWhiteSpace(layer.Title))
            {
                AutomationProperties.SetHelpText(tile,layer.Title);
                ToolTip.SetTip(tile,layer.Picture == null ? layer.Title + "\n" + L("编辑文字 (F2)","Edit text (F2)") : layer.Title);
            }
            menu.Items.Add(w.Item(L("重命名…","Rename…"), () => EditLayer(true)));
            menu.Items.Add(w.Item(L("从画布移除","Remove from Canvas"), RemoveLayer));
            tile.ContextMenu = menu;
            Point? start = null;
            Point press = default;
            int pointerId = 0;
            bool dragging = false;
            void Restore()
            {
                start = null;
                Canvas.SetLeft(tile,layer.X);
                Canvas.SetTop(tile,layer.Y);
                abortDrag = null;
            }
            void Track(PointerEventArgs e)
            {
                if (start is not Point origin || e.Pointer.Id != pointerId) return;
                // Match the five-point drag threshold in window coordinates, independent of canvas zoom.
                if (!dragging && ((Vector)(e.GetPosition(null) - press)).Length < 5) return;
                dragging = true;
                var at = e.GetPosition(canvas);
                Canvas.SetLeft(tile,Math.Clamp(layer.X + at.X - origin.X,0,CreativeBoard.Width-layer.Width));
                Canvas.SetTop(tile,Math.Clamp(layer.Y + at.Y - origin.Y,0,CreativeBoard.Height-layer.Height));
            }
            tile.PointerPressed += (_,e) =>
            {
                if (busy || abortDrag != null || !e.GetCurrentPoint(tile).Properties.IsLeftButtonPressed) return;
                tile.Focus();
                selectedId = layer.Id;
                start = e.GetPosition(canvas);
                press = e.GetPosition(null);
                pointerId = e.Pointer.Id;
                dragging = false;
                abortDrag = Restore;
                e.Pointer.Capture(tile);
                e.Handled = true;
            };
            tile.PointerMoved += (_,e) => Track(e);
            tile.PointerCaptureLost += (_,e) => { if (start != null && e.Pointer.Id == pointerId) Restore(); };
            tile.PointerReleased += async (_,e) =>
            {
                if (start == null || e.Pointer.Id != pointerId || current == null || canvas != surface) return;
                Track(e);
                double x = Canvas.GetLeft(tile), y = Canvas.GetTop(tile);
                start = null;
                abortDrag = null;
                e.Pointer.Capture(null);
                if (layer.X != x || layer.Y != y)
                {
                    var board = current.Board;
                    var hadFocus = tile.IsFocused;
                    await Run(async token =>
                    {
                        try { await Save(board.Move(layer.Id,x,y), token); }
                        finally
                        {
                            // A committed save replaces the surface. A cancelled write leaves its drag preview.
                            if (canvas == surface) Restore();
                        }
                    });
                    ResumeMove(board,hadFocus);
                }
            };
            tile.KeyDown += async (_,e) =>
            {
                if (busy || current == null || canvas != surface) return;
                if (layer.Picture == null && e.Key == Key.F2 && e.KeyModifiers == KeyModifiers.None)
                {
                    e.Handled = true;
                    await EditText();
                    return;
                }
                var (dx,dy) = e.Key switch { Key.Left => (-1,0), Key.Right => (1,0), Key.Up => (0,-1), Key.Down => (0,1), _ => (0,0) };
                if (dx == 0 && dy == 0) return;
                e.Handled = true;
                selectedId = layer.Id;
                var step = e.KeyModifiers.HasFlag(KeyModifiers.Shift) ? 10 : 1;
                var moved = current.Board.Move(layer.Id,layer.X+dx*step,layer.Y+dy*step);
                if (current.Board.Layers.SequenceEqual(moved.Layers)) return;
                var hadFocus = tile.IsFocused;
                await Run(token => Save(moved,token));
                ResumeMove(moved,hadFocus);
            };
        }

        internal static FilePickerSaveOptions ExportOptions(string title, bool canvas)
        {
            string suffix = canvas ? ".floeCanvas" : ".png";
            var stem = title.EndsWith(suffix,StringComparison.OrdinalIgnoreCase) ? title[..^suffix.Length] : title;
            var name = stem.Replace('/','-').Replace('\\','-') + suffix;
            if (stem.Length == 0 || !WorkspaceTransfer.FolderName(name) ||
                name.Any(c => char.GetUnicodeCategory(c) == System.Globalization.UnicodeCategory.Format))
                name = "Floe" + suffix;
            return new()
            {
                SuggestedFileName = name, DefaultExtension = suffix[1..], ShowOverwritePrompt = false,
                FileTypeChoices = [new FilePickerFileType(canvas ? "Floe Canvas" : "PNG") { Patterns = ["*" + suffix] }]
            };
        }

        async Task Export(bool canvas, CancellationToken ct)
        {
            ct.ThrowIfCancellationRequested();
            if (current is not { } owner || !visible || closed || w.Exiting) return;
            var file = await w.StorageProvider.SaveFilePickerAsync(ExportOptions(owner.Board.Name,canvas));
            ct.ThrowIfCancellationRequested();
            if (file == null || !ReferenceEquals(current,owner) || !visible || closed || w.Exiting) return;
            await ExportFile(canvas, file.TryGetLocalPath() ?? throw new InvalidDataException(), ct);
        }

        internal async Task ExportFile(bool canvas,string path,CancellationToken ct)
        {
            var board = current!.Board;
            if (surface == null || surface.Bounds.Width <= 0) throw new InvalidOperationException();
            byte[] bytes;
            if (canvas) bytes = await Task.Run(() => CreativeArchive.Encode(board,ct),ct);
            else
            {
                using var bitmap = new RenderTargetBitmap(new PixelSize(CreativeBoard.Width,CreativeBoard.Height),new Vector(96,96));
                bitmap.Render(surface);
                using var memory = new MemoryStream();
                bitmap.Save(memory);
                bytes = memory.ToArray();
            }
            ct.ThrowIfCancellationRequested();
            await Task.Run(() => CreativeStorage.Export(path,bytes,canvas ? ".floeCanvas" : ".png",ct),ct);
            if (visible && !closed && !ct.IsCancellationRequested) status.Text = L("已导出","Exported");
        }
    }
}
