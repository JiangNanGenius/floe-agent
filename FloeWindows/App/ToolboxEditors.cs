// SPDX-License-Identifier: MPL-2.0
using Avalonia.Platform.Storage;
using Avalonia.Automation;

namespace Floe.Windows;

internal sealed partial class Workbench
{
    private sealed partial class ToolboxPane
    {
        private void TextTools(StackPanel body, bool json)
        {
            var source = Editor("input", json ? L("输入 JSON", "Enter JSON") : L("输入文本", "Enter text"), true);
            var output = Editor("output", L("结果", "Result"), true);
            output.IsReadOnly = true;
            var choices = new WrapPanel();
            body.Children.Add(source);
            body.Children.Add(choices);
            var note = Named(Note(body), "message", L("提示", "Message"));
            body.Children.Add(output);
            string value = "";
            string? original = null;
            var copy = Copy(() => value, note);
            Button use = null!, undo = null!;
            use = Action("reuse", L("用作输入", "Use as input"), () =>
            {
                if (value.Length == 0) return;
                original = source.Text ?? "";
                source.Text = value;
                Reset();
                source.Focus();
            });
            undo = Action("undo", L("还原输入", "Restore input"), () =>
            {
                if (original == null) return;
                string text = original;
                original = null;
                source.Text = text;
                Reset();
                source.Focus();
            });
            body.Children.Add(Row(copy, use, undo));
            void Reset()
            {
                if (content.Content == body) Cancel();
                output.Text = value = note.Text = "";
                copy.IsEnabled = use.IsEnabled = false;
                undo.IsEnabled = original != null;
            }
            Watch(source, Reset);
            Reset();
            void Add(TextOperation op, string label)
            {
                var button = Named(w.ButtonOf(label, async () =>
                {
                    if (closed || content.Content != body) return;
                    var text = source.Text ?? "";
                    Reset();
                    await Run(note, token => Task.FromResult(ToolboxText.Transform(text, op, token)), result =>
                    {
                        value = result;
                        bool clipped = result.Length > 32000;
                        int length = clipped && char.IsHighSurrogate(result[31999]) ? 31999 : 32000;
                        output.Text = clipped ? result[..length] + "…" : result;
                        if (clipped) note.Text = L("仅预览部分内容，复制可取完整结果。", "Partial preview. Copy for the full result.");
                        copy.IsEnabled = value.Length > 0;
                        use.IsEnabled = copy.IsEnabled && System.Text.Encoding.UTF8.GetByteCount(value) <= ToolboxText.Limit;
                    });
                }, choices.Children.Count == 0), op.ToString(), label);
                button.Margin = new(0, 0, 4, 4);
                button.Padding = new(10, 8);
                choices.Children.Add(button);
            }
            if (json)
            {
                Add(TextOperation.Format, L("格式化", "Format"));
                Add(TextOperation.Compact, L("压缩", "Compact"));
                Add(TextOperation.Sort, L("按键排序", "Sort keys"));
            }
            else
            {
                Add(TextOperation.Base64, L("Base64 编码", "Base64 encode"));
                Add(TextOperation.Decode64, L("Base64 解码", "Base64 decode"));
                Add(TextOperation.Url, L("URL 编码", "URL encode"));
                Add(TextOperation.Unescape, L("URL 解码", "URL decode"));
            }
        }

        private void Checksum(StackPanel body)
        {
            string? path = null;
            string hash = "";
            string choose = L("选择文件", "Choose file");
            var file = w.Single(L("未选择文件", "No file selected"), 14);
            var toolbar = GridOf("Auto,*");
            Place(toolbar, file, 1).Margin = new(12, 0, 0, 0);
            body.Children.Add(toolbar);
            var digest = Editor("digest", "SHA-256", true);
            digest.IsReadOnly = true;
            digest.MinHeight = 72;
            body.Children.Add(digest);
            var meter = Named(new ProgressBar { Maximum = 100, IsVisible = false }, "progress", L("校验进度", "Progress"));
            body.Children.Add(meter);
            var note = Note(body);
            var expected = Editor("list", L("粘贴 SHA-256 摘要或校验清单", "Paste a SHA-256 digest or manifest"), true);
            var comparison = Named(w.Text("", 14, true), "check", L("比对结果", "Comparison"));
            var copy = Copy(() => hash, note);
            var cancel = Action("cancel", L("取消", "Cancel"), () =>
            {
                Cancel();
                note.Text = L("已取消。", "Cancelled.");
            });
            void Compare()
            {
                var result = ToolboxText.Compare(hash, path == null ? "" : Path.GetFileName(path), expected.Text ?? "");
                comparison.Text = hash == "" ? "" : result switch
                {
                    CheckResult.Match => L("摘要一致", "Matches"),
                    CheckResult.Different => L("摘要不一致", "Does not match"),
                    CheckResult.Ambiguous => L("清单中有多个同名文件。", "Multiple entries have this name."),
                    CheckResult.Missing => L("清单中未找到此文件。", "No entry for this file."),
                    CheckResult.Invalid => L("摘要或清单格式无效。", "Invalid digest or manifest."),
                    _ => ""
                };
                comparison.Foreground = result == CheckResult.Match ? w.Accent : w.PendingInk;
            }
            Watch(expected, Compare);
            Button retry = null!;
            retry = Action("retry", L("重新校验", "Recheck"), () => { if (path != null) _ = Verify(path); });
            void Busy(bool busy)
            {
                meter.IsVisible = cancel.IsVisible = busy;
                copy.IsEnabled = !busy && hash != "";
                retry.IsVisible = !busy && path != null;
            }
            Busy(false);
            body.Children.Add(Row(copy, retry, cancel));
            body.Children.Add(expected);
            body.Children.Add(comparison);
            async Task Verify(string selectedFile)
            {
                if (closed || content.Content != body) return;
                Cancel();
                path = selectedFile;
                file.Text = Path.GetFileName(path);
                digest.Text = hash = comparison.Text = "";
                meter.Value = 0;
                await Run(note, token => ToolboxText.Hash(selectedFile, percent =>
                    Dispatcher.UIThread.Post(() =>
                    {
                        if (pending?.Token == token && !closed) meter.Value = percent;
                    }), token), text =>
                {
                    digest.Text = hash = text;
                    Compare();
                }, Busy);
            }
            var picker = Named(w.ButtonOf(choose, async () =>
            {
                if (closed || content.Content != body) return;
                try
                {
                    string? chosen;
                    if (Program.Smoke && Environment.GetEnvironmentVariable("FLOE_TEST_TOOLBOX") != null)
                        chosen = Path.Combine(w.db.DirectoryPath, "sample.txt");
                    else
                    {
                        var items = await Window.StorageProvider.OpenFilePickerAsync(new() { AllowMultiple = false });
                        if (items.Count == 0) return;
                        chosen = items[0].TryGetLocalPath();
                    }
                    if (chosen == null) throw new IOException();
                    await Verify(chosen);
                }
                catch { note.Text = L("无法打开此文件。", "Cannot open this file."); }
            }, true), "pick", choose);
            Place(toolbar, picker);
        }
    }
}
