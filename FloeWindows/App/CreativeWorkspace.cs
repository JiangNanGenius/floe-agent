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
        readonly TextBlock status;
        readonly List<Bitmap> images = [];
        CancellationTokenSource? operation;
        CreativeStorage? storage;
        CreativeStorage.Snapshot? current;
        Canvas? surface;
        bool busy, closed, trash;
        Guid? selectedId;
        Action? abortDrag;
        string L(string zh, string en) => w.T(zh,en);
        CreativeStorage Library => storage ??= new CreativeStorage(w.db.DirectoryPath);

        internal CreativePane(Workbench owner)
        {
            w = owner;
            layout.Margin = new Thickness(18);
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
            if (current == null) return false;
            _ = Run(Refresh);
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
            surface = null;
            content.Content = null;
            foreach (var bitmap in images) bitmap.Dispose();
            images.Clear();
        }

        async Task Refresh(CancellationToken ct)
        {
            var result = await Task.Run(() => Library.List(ct), ct);
            ct.ThrowIfCancellationRequested();
            current = null;
            selectedId = null;
            ReleaseBoard();
            tools.Children.Clear();
            var shortcuts = new StackPanel { Spacing=8 };
            if (!trash)
            {
                shortcuts.Children.Add(w.Caption(L("快速操作","Quick actions")));
                var create=w.Nav("creative",L("新建画布","New canvas"), () => Run(async token =>
                {
                    var name = await Prompt(L("新建画布","New canvas"), "", false);
                    if (name != null) await Save(CreativeBoard.Create(name), token);
                }));
                create.Background=w.PanelColor;
                shortcuts.Children.Add(create);
                Tool("导入画布","Import canvas", token => Import(true,token));
            }
            Tool(trash ? "画布列表" : "最近删除", trash ? "Canvases" : "Recently deleted", async token =>
            {
                trash = !trash;
                try { await Refresh(token); } catch { trash = !trash; throw; }
            });
            var filter=new TextBox { Watermark=L("查找画布","Find canvases"),CornerRadius=new(8),Width=200,
                Margin=new(0,0,6,8) };
            AutomationProperties.SetName(filter,filter.Watermark);
            AutomationProperties.SetAutomationId(filter,"creative.search");
            tools.Children.Insert(0,filter);
            var list = new StackPanel { Spacing = 8 };
            foreach (var entry in result.Entries.Where(e => e.Deleted == trash))
            {
                var line = GridOf("*,Auto");
                var label = w.Text(entry.Name, 15, true);
                label.TextTrimming = TextTrimming.CharacterEllipsis;
                label.MaxLines = 2;
                if (trash) Place(line,label);
                else
                {
                    var open = w.ButtonOf(entry.Name, () => Run(async token =>
                    {
                        var snapshot = await Task.Run(() => Library.Open(entry,token),token);
                        token.ThrowIfCancellationRequested();
                        Edit(snapshot);
                    }));
                    var date = w.Text(entry.Updated.ToLocalTime().ToString("g"),12);
                    date.Foreground = w.Muted;
                    open.Content = new StackPanel { Spacing = 3, Children = { label, date } };
                    open.HorizontalAlignment = HorizontalAlignment.Stretch;
                    open.HorizontalContentAlignment = HorizontalAlignment.Left;
                    AutomationProperties.SetName(open, entry.Name);
                    Place(line, open);
                }
                Place(line, w.ButtonOf(trash ? L("恢复","Restore") : L("删除","Delete"), () => Run(async token =>
                {
                    await Task.Run(() => Library.ToggleTrash(entry,token),token);
                    await Refresh(token);
                })), 1);
                list.Children.Add(w.Box(line, w.Tint, 8));
            }
            if (list.Children.Count == 0)
                list.Children.Add(w.Text(trash ? L("没有已删除的画布","No deleted canvases") : L("暂无画布","No canvases yet")));
            var entries=result.Entries.Where(e=>e.Deleted==trash).ToList();
            if (entries.Count>0)
            {
                var noMatch=w.Text(L("无匹配结果","No matches"));
                noMatch.IsVisible=false;
                list.Children.Add(noMatch);
                filter.TextChanged+=(_,_) =>
                {
                    var query=filter.Text?.Trim()??"";
                    for (int i=0;i<entries.Count;i++)
                        list.Children[i].IsVisible=entries[i].Name.Contains(query,StringComparison.OrdinalIgnoreCase) ||
                            entries[i].Text.Contains(query,StringComparison.OrdinalIgnoreCase);
                    noMatch.IsVisible=!list.Children.Take(entries.Count).Any(row=>row.IsVisible);
                };
            }
            shortcuts.Children.Add(w.Caption(trash ? L("最近删除","Recently deleted") : L("画布","Canvases")));
            shortcuts.Children.Add(list);
            content.Content = new ScrollViewer { Content = shortcuts };
            status.Text = result.Failed > 0 ? L("部分画布无法读取，原件已保留。","Some canvases could not be read. Originals were kept.") : "";
        }

        async Task<string?> Prompt(string title, string initial, bool multiline)
        {
            var field = new TextBox { Text = initial, AcceptsReturn = multiline, MaxLength = multiline ? 2048 : 100,
                TextWrapping = TextWrapping.Wrap, MinHeight = multiline ? 116 : 36, MaxHeight = 240 };
            AutomationProperties.SetName(field,title);
            var form = new StackPanel { Spacing = 14 };
            form.Children.Add(field);
            var editor = w.Dialog(title,form,430,multiline ? 310 : 210);
            var save = w.Do(L("保存","Save"), () => editor.Close(field.Text?.Trim()), true);
            save.IsDefault = !multiline;
            save.IsEnabled = !string.IsNullOrWhiteSpace(initial);
            field.TextChanged += (_,_) => save.IsEnabled = !string.IsNullOrWhiteSpace(field.Text);
            var cancel = w.Do(L("取消","Cancel"), () => editor.Close());
            cancel.IsCancel = true;
            form.Children.Add(Row(cancel,save));
            editor.Opened += (_,_) => { field.Focus(); field.SelectAll(); };
            return await Ask<string?>(editor);
        }

        async Task Save(CreativeBoard board, CancellationToken ct)
        {
            ct.ThrowIfCancellationRequested();
            var expected = current?.Hash;
            var snapshot = await Task.Run(() => Library.Save(board, expected, ct),ct);
            ct.ThrowIfCancellationRequested();
            Edit(snapshot);
            status.Text = L("已保存","Saved");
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
            Tool("重命名","Rename", async token =>
            {
                var name = await Prompt(L("重命名","Rename"),board.Name,false);
                if (name != null) await Save(board with { Name = CreativeBoard.CheckName(name) },token);
            });
            Tool("添加文字","Add text",async token =>
            {
                var text = await Prompt(L("添加文字","Add text"),"",true);
                if (text != null) await Save(board.Add(text),token);
            },true);
            Tool("添加图片","Add image",token => Import(false,token));
            Tool("导出图片","Export PNG", token => Export(false,token)).IsEnabled = board.Layers.Length > 0;
            Tool("导出画布","Export canvas",token => Export(true,token));
            var title = w.Text(board.Name,16,true);
            title.MaxLines = 1;
            title.TextTrimming = TextTrimming.CharacterEllipsis;
            title.Margin = new Thickness(0,0,6,8);
            tools.Children.Add(title);
            Draw();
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

        void Wire(Border tile,CreativeLayer layer,Canvas canvas)
        {
            Point? start = null;
            void Restore()
            {
                start = null;
                Canvas.SetLeft(tile,layer.X);
                Canvas.SetTop(tile,layer.Y);
                abortDrag = null;
            }
            void Track(Point at)
            {
                if (start is not Point origin) return;
                Canvas.SetLeft(tile,Math.Clamp(layer.X + at.X - origin.X,0,CreativeBoard.Width-layer.Width));
                Canvas.SetTop(tile,Math.Clamp(layer.Y + at.Y - origin.Y,0,CreativeBoard.Height-layer.Height));
            }
            tile.PointerPressed += (_,e) =>
            {
                if (busy || abortDrag != null || !e.GetCurrentPoint(tile).Properties.IsLeftButtonPressed) return;
                tile.Focus();
                selectedId = layer.Id;
                start = e.GetPosition(canvas);
                abortDrag = Restore;
                e.Pointer.Capture(tile);
                e.Handled = true;
            };
            tile.PointerMoved += (_,e) => Track(e.GetPosition(canvas));
            tile.PointerCaptureLost += (_,_) => { if (start != null) Restore(); };
            tile.PointerReleased += async (_,e) =>
            {
                if (start == null || current == null || canvas != surface) return;
                Track(e.GetPosition(canvas));
                double x = Canvas.GetLeft(tile), y = Canvas.GetTop(tile);
                start = null;
                abortDrag = null;
                e.Pointer.Capture(null);
                if (layer.X != x || layer.Y != y)
                    await Run(token => Save(current.Board.Move(layer.Id,x,y), token));
            };
            tile.KeyDown += async (_,e) =>
            {
                if (busy || current == null || canvas != surface) return;
                var (dx,dy) = e.Key switch { Key.Left => (-1,0), Key.Right => (1,0), Key.Up => (0,-1), Key.Down => (0,1), _ => (0,0) };
                if (dx == 0 && dy == 0) return;
                e.Handled = true;
                selectedId = layer.Id;
                var step = e.KeyModifiers.HasFlag(KeyModifiers.Shift) ? 10 : 1;
                await Run(token => Save(current.Board.Move(layer.Id,layer.X+dx*step,layer.Y+dy*step),token));
                if (visible && !closed && surface != null && selectedId == layer.Id)
                {
                    int index = Array.FindIndex(current.Board.Layers,l => l.Id == layer.Id);
                    if (index >= 0 && index < surface.Children.Count) surface.Children[index].Focus();
                }
            };
        }

        async Task Export(bool canvas, CancellationToken ct)
        {
            string suffix = canvas ? ".floeCanvas" : ".png";
            var file = await w.StorageProvider.SaveFilePickerAsync(new()
            {
                SuggestedFileName = "Floe" + suffix, DefaultExtension = suffix[1..],
                FileTypeChoices = [new FilePickerFileType(canvas ? "Floe Canvas" : "PNG") { Patterns = ["*" + suffix] }]
            });
            ct.ThrowIfCancellationRequested();
            if (file == null) return;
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
