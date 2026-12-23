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
    }
}
