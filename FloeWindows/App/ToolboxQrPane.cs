// SPDX-License-Identifier: MPL-2.0
using Avalonia.Media.Imaging;
using Avalonia.Platform.Storage;

namespace Floe.Windows;

internal sealed partial class Workbench
{
    private sealed partial class ToolboxPane
    {
        private void Qr(StackPanel body)
        {
            var input = Editor("qr-input", L("输入文本或网址", "Enter text or a URL"), true);
            input.MinHeight = 90;
            body.Children.Add(input);
            int[] scales = [4, 6, 8, 12, 16];
            var correction = Named(new ComboBox { ItemsSource = ToolboxQr.Levels, SelectedIndex = 1, MinWidth = 66 },
                "level", L("纠错", "Correction"));
            var scale = Named(new ComboBox { ItemsSource = scales.Select(s => s + "×").ToArray(), SelectedIndex = 2, MinWidth = 76 },
                "scale", L("倍率", "Scale"));
            var options = new WrapPanel();
            options.Children.Add(Row(w.Text(L("纠错", "Correction")), correction,
                w.Text(L("倍率", "Scale")), scale));
            body.Children.Add(options);
            var note = Note(body);
            var preview = Named(new Image { MaxHeight = 252, Stretch = Stretch.Uniform }, "preview", L("二维码预览", "QR preview"));
            RenderOptions.SetBitmapInterpolationMode(preview, BitmapInterpolationMode.None);
            body.Children.Add(preview);
            byte[]? png = null;
            Bitmap? current = null;
            bool saving = false;
            string saveLabel = L("保存图片", "Save PNG");
            Button save = null!;
            save = Named(w.ButtonOf(saveLabel, Save), "save", saveLabel);
            save.IsEnabled = false;
            void Reset()
            {
                if (body == content.Content) Cancel();
                save.IsEnabled = false;
                png = null;
                preview.Source = null;
                current?.Dispose(); current = null;
                note.Text = "";
            }
            Watch(input, Reset);
            correction.SelectionChanged += (_, _) => Reset();
            scale.SelectionChanged += (_, _) => Reset();
            Window.Closed += (_, _) => Reset();
            var generateLabel = L("生成", "Generate");
            var make = Named(w.ButtonOf(generateLabel, async () =>
            {
                if (closed || body != content.Content) return;
                Reset();
                string text = input.Text ?? "";
                int level = correction.SelectedIndex, index = scale.SelectedIndex;
                if (index < 0 || level < 0) return;
                await Run(note, token => Task.FromResult(ToolboxQr.Generate(text, level, scales[index], token)), bytes =>
                {
                    using var stream = new MemoryStream(bytes);
                    current = new Bitmap(stream);
                    preview.Source = current;
                    png = bytes;
                    save.IsEnabled = !saving;
                });
            }, true), "generate", generateLabel);
            var actions = Row(make, save);
            actions.Margin = new(8, 0, 0, 0);
            options.Children.Add(actions);

            QrReader(body, input);

            async Task Save()
            {
                if (saving || png is not { } bytes || closed || body != content.Content) return;
                saving = true; save.IsEnabled = false;
                bool Valid() => !closed && png == bytes && content.Content == body;
                string? staging = null;
                try
                {
                    string? target;
                    if (Program.Smoke && Environment.GetEnvironmentVariable("FLOE_TEST_TOOLBOX") != null)
                        target = Path.Combine(w.db.DirectoryPath, "code.png");
                    else
                    {
                        var selected = await Window.StorageProvider.SaveFilePickerAsync(new()
                        {
                            SuggestedFileName = "QR.png", DefaultExtension = "png", ShowOverwritePrompt = true,
                            FileTypeChoices = [new FilePickerFileType("PNG") { Patterns = ["*.png"] }]
                        });
                        if (selected == null || !Valid()) return;
                        target = selected.TryGetLocalPath();
                    }
                    if (target == null || !Path.IsPathFullyQualified(target) ||
                        target.StartsWith(@"\\") || target.StartsWith("//") ||
                        !string.Equals(Path.GetExtension(target), ".png", StringComparison.OrdinalIgnoreCase) ||
                        OperatingSystem.IsWindows() && new DriveInfo(Path.GetPathRoot(target)!).DriveType == DriveType.Network)
                        throw new IOException();
                    var file = new FileInfo(target);
                    bool replace = file.Exists;
                    var before = file.LastWriteTimeUtc;
                    string temp = Path.Combine(file.DirectoryName!, ".floe-" + Guid.NewGuid().ToString("N") + ".tmp");
                    await using (var output = new FileStream(temp, FileMode.CreateNew, FileAccess.Write, FileShare.None, 4096, true))
                    {
                        staging = temp;
                        await output.WriteAsync(bytes);
                        await output.FlushAsync();
                    }
                    if (!Valid()) return;
                    file.Refresh();
                    if (file.Exists != replace || replace && (file.LastWriteTimeUtc != before || file.LinkTarget != null))
                        throw new IOException();
                    File.Move(temp, target, replace);
                    staging = null;
                    note.Text = L("已保存图片", "PNG saved");
                }
                catch { if (Valid()) note.Text = L("保存失败，请选择本地 PNG 文件。", "Could not save. Choose a local PNG file."); }
                finally
                {
                    if (staging != null) try { File.Delete(staging); } catch (IOException) { } catch (UnauthorizedAccessException) { }
                    saving = false;
                    save.IsEnabled = !closed && png != null;
                }
            }
        }

        private Action? qrPageChanged;

        private void QrReader(StackPanel body, TextBox input)
        {
            var panel = new StackPanel { Spacing = 8, IsVisible = false };
            var status = Note(panel);
            Named(status, "qr.status", L("识别状态", "Read status"));
            var results = new StackPanel { Spacing = 10 };
            panel.Children.Add(results);
            body.Children.Add(panel);
            int generation = 0, revision = 0;
            bool picking = false;
            CancellationTokenSource? active = null;
            Button choose = null!, stop = null!;
            choose = Action("qr.open", L("从图片读取…", "Read from image…"), () => _ = Choose());
            stop = Action("qr.stop", L("取消", "Cancel"), CancelRead);
            stop.IsVisible = false;
            panel.Children.Insert(0, Row(choose, stop));
            Watch(input, () => revision++);
            qrPageChanged = Changed;
            Window.Closed += (_, _) => Changed();

            bool Visible() => !closed && content.Content == body;

            void Changed()
            {
                int page = ++generation;
                CancelRead();
                picking = false;
                choose.IsEnabled = true;
                panel.IsVisible = Visible() && QrReadSession.Capability.Available;
                if (Visible() && !panel.IsVisible) _ = Check();
                async Task Check()
                {
                    if (await QrReadSession.Capability.Check() && page == generation && Visible())
                        panel.IsVisible = true;
                }
            }

            void CancelRead()
            {
                if (active == null) return;
                var previous = active;
                active = null;
                previous.Cancel();
                status.Text = "";
                stop.IsVisible = false;
                choose.IsEnabled = true;
            }

            async Task Choose()
            {
                if (!Visible() || picking || active != null) return;
                if (!QrReadSession.Capability.Available) { Changed(); return; }
                int page = generation;
                bool Current() => Visible() && page == generation;
                picking = true;
                choose.IsEnabled = false;
                status.Text = "";
                string path;
                try
                {
                    var items = await Window.StorageProvider.OpenFilePickerAsync(new()
                    {
                        Title = L("选择图片", "Choose image"), AllowMultiple = false,
                        FileTypeFilter = [new FilePickerFileType("PNG / JPEG") { Patterns = ["*.png","*.jpg","*.jpeg"] }]
                    });
                    if (!Current() || items.Count == 0) return;
                    results.Children.Clear();
                    path = items.Single().TryGetLocalPath() ?? throw new IOException();
                }
                catch (Exception ex) when (ex is not OutOfMemoryException)
                {
                    if (Current() && ex is not OperationCanceledException)
                        status.Text = L("请选择本机图片。", "Choose a local image.");
                    return;
                }
                finally
                {
                    if (Current()) { picking = false; choose.IsEnabled = true; }
                }

                using var source = active = new CancellationTokenSource();
                choose.IsEnabled = false;
                stop.IsVisible = true;
                status.Text = L("正在识别…", "Reading…");
                try
                {
                    var values = await Task.Run(() => QrReadSession.Read(path, source.Token), source.Token);
                    if (!Current() || source != active) return;
                    status.Text = values.Length == 0 ? L("未发现二维码。", "No QR codes found.") : "";
                    for (int i = 0; i < values.Length; i++) Show(values[i], i + 1);
                }
                catch (Exception ex) when (ex is not OutOfMemoryException)
                {
                    if (Current() && source == active)
                        status.Text = ex is ToolboxError error ? error.Display(w.prefs.Chinese) :
                            L("无法读取，请重试或选择其他 PNG 或 JPEG 图片。", "Could not read the image. Retry or choose another PNG or JPEG.");
                }
                finally
                {
                    if (source == active)
                    {
                        active = null;
                        choose.IsEnabled = true;
                        stop.IsVisible = false;
                    }
                }
            }

            void Show(string text, int number)
            {
                var row = new StackPanel { Spacing = 4 };
                results.Children.Add(row);
                bool Current() => Visible() && !picking && active == null && results.Children.Contains(row);
                row.Children.Add(w.Text(L($"结果 {number}", $"Result {number}"), 13));
                var value = new TextBox { Text = text, IsReadOnly = true, AcceptsReturn = true, MaxHeight = 128,
                    TextWrapping = TextWrapping.Wrap, Watermark = L("空内容", "Empty text") };
                row.Children.Add(Named(value, $"qr.value.{number}", L($"结果 {number}", $"Result {number}")));
                var copy = Action($"qr.copy.{number}", L("复制", "Copy"), () => _ = CopyText());
                Button use = null!;
                use = Action($"qr.use.{number}", L("用于生成", "Use as input"), () => _ = Use());
                if (text.Length == 0) use.IsEnabled = false;
                row.Children.Add(Row(copy, use));

                async Task CopyText()
                {
                    if (!Current() || Window.Clipboard == null) return;
                    try { await Window.Clipboard.SetTextAsync(text); }
                    catch { if (Current()) status.Text = L("复制失败，请重试。", "Could not copy. Try again."); }
                }

                async Task Use()
                {
                    if (!Current() || !use.IsEnabled || TextFlowView.Composing(input)) return;
                    if (value.Text != text)
                    {
                        status.Text = L("无法完整填入，请复制原文。", "This text cannot be inserted intact. Copy the original instead.");
                        return;
                    }
                    int page = generation, before = revision;
                    use.IsEnabled = false;
                    try
                    {
                        if (input.Text != text && !string.IsNullOrEmpty(input.Text) &&
                            !await w.ConfirmIn(Window, L("替换当前二维码输入内容？", "Replace the current QR input?"))) return;
                        if (!Current() || generation != page || revision != before || TextFlowView.Composing(input)) return;
                        if (input.Text != text) input.Text = text;
                        input.Focus();
                    }
                    finally { use.IsEnabled = true; }
                }
            }
        }
    }
}
