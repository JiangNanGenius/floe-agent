// SPDX-License-Identifier: MPL-2.0
using Avalonia.Platform.Storage;
using Avalonia.Automation;
using Avalonia.Input;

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
            (string Text, TextOperation Action)? original = null;
            var operations = new Dictionary<TextOperation, Button>();
            var current = json ? TextOperation.Format : TextOperation.Base64;

            bool Current() => !closed && content.Content == body && !TextFlowView.Composing(source);

            void Select(TextOperation op)
            {
                current = op;
                foreach (var (key, button) in operations)
                {
                    button.Background = key == op ? Blue : Brushes.Transparent;
                    button.Foreground = key == op ? Brushes.White : w.Ink;
                    AutomationProperties.SetHelpText(button, key == op ? "Ctrl+Enter" : "");
                    ToolTip.SetTip(button, key == op ? "Ctrl+Enter" : null);
                }
            }

            var copy = Copy(() => value, note);
            Button use = null!, undo = null!;
            use = Action("reuse", L("用作输入", "Use as input"), () =>
            {
                if (!Current() || !use.IsEnabled || value.Length == 0) return;
                var before = (source.Text ?? "", current);
                source.Text = value;
                original = before;
                Select(current switch
                {
                    TextOperation.Base64 => TextOperation.Decode64,
                    TextOperation.Decode64 => TextOperation.Base64,
                    TextOperation.Url => TextOperation.Unescape,
                    TextOperation.Unescape => TextOperation.Url,
                    _ => current
                });
                Reset();
                source.Focus();
            });
            undo = Action("undo", L("还原输入", "Restore input"), () =>
            {
                if (!Current() || original is not { } previous) return;
                original = null;
                source.Text = previous.Text;
                Select(previous.Action);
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
            Watch(source, () => { original = null; Reset(); });
            Reset();
            body.AddHandler(InputElement.KeyDownEvent, async (_, e) =>
            {
                if (e.Handled || e.Key != Key.Enter || e.KeyModifiers != KeyModifiers.Control || !Current()) return;
                e.Handled = true;
                if (pending == null && !string.IsNullOrEmpty(source.Text)) await ConvertInput(current);
            }, Avalonia.Interactivity.RoutingStrategies.Tunnel);

            async Task ConvertInput(TextOperation op)
            {
                if (!Current()) return;
                var text = source.Text ?? "";
                Select(op);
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
            }

            void Add(TextOperation op, string label)
            {
                var button = Named(w.ButtonOf(label, () => ConvertInput(op)), op.ToString(), label);
                operations.Add(op, button);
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
            Select(current);
        }

        private readonly ChecksumSession checksums = new();
        private Action? checksumPageChanged;

        private void Checksum(StackPanel body)
        {
            string? path = null;
            ChecksumSession.Result? result = null;
            string[] algorithms = [];
            string[] lists = ["", ""];
            int[] selectedAlgorithms = [0, 0];
            int mode = 0, selection = 0;
            bool busy = false, changing = false;
            CancellationTokenSource? comparison = null;
            bool Current() => !closed && content.Content == body;
            var source = Named(new ComboBox { ItemsSource = new[] { L("文件", "File"), L("文本", "Text") },
                SelectedIndex = 0, MinWidth = 116 }, "source", L("来源", "Source"));
            var algorithm = Named(new ComboBox { MinWidth = 136 }, "algorithm", L("算法", "Algorithm"));
            body.Children.Add(Row(source, algorithm));
            var file = w.Single(L("未选择文件", "No file selected"), 14);
            var toolbar = GridOf("Auto,*");
            Place(toolbar, file, 1).Margin = new(12, 0, 0, 0);
            body.Children.Add(toolbar);
            var text = Editor("verifyText", L("输入待校验文本", "Text to verify"), true);
            var hint = w.Text(L("最多 1 MiB UTF-8 文本。空格和换行也会影响结果。",
                "Up to 1 MiB of UTF-8 text. Spaces and line breaks affect the result."), 13);
            hint.Foreground = w.Muted;
            body.Children.Add(text);
            body.Children.Add(hint);
            var meter = Named(new ProgressBar { Maximum = 100 }, "progress", L("校验进度", "Progress"));
            body.Children.Add(meter);
            var note = Named(Note(body), "checksumNote", L("提示", "Message"));
            var digest = Editor("digest", L("校验值", "Checksum"), true);
            digest.IsReadOnly = true;
            digest.MinHeight = 72;
            var expected = Editor("list", L("比较校验值", "Compare checksum"), true);
            expected.MinHeight = 80;
            var status = Named(w.Text("", 14, true), "check", L("比对结果", "Comparison"));
            string choose = L("选择文件", "Choose file");
            Button picker = null!, copy = null!, retry = null!, calculate = null!, cancel = null!;
            picker = Named(w.ButtonOf(choose, Pick, true), "pick", choose);
            Place(toolbar, picker);
            copy = Copy(() => Current() ? result?.Hex ?? "" : "", note);
            retry = Action("retry", L("重新校验", "Recheck"), Start);
            calculate = Action("hashText", L("计算", "Calculate"), Start, true);
            cancel = Action("cancel", L("停止校验", "Stop"), () =>
            {
                if (!Current() || !busy) return;
                Cancel();
                note.Text = L("已取消。", "Cancelled.");
            });
            body.Children.Add(Row(calculate, retry, cancel, copy));
            body.Children.Add(digest);
            body.Children.Add(expected);
            body.Children.Add(status);

            string? SelectedAlgorithm()
            {
                int i = algorithm.SelectedIndex;
                return i >= 0 && i < algorithms.Length ? algorithms[i] : null;
            }
            void Controls()
            {
                bool ready = SelectedAlgorithm() != null;
                picker.IsEnabled = ready && !busy;
                toolbar.IsVisible = mode == 0;
                text.IsVisible = hint.IsVisible = mode == 1;
                meter.IsVisible = cancel.IsVisible = busy;
                copy.IsEnabled = !busy && result != null;
                retry.IsVisible = !busy && (!ready || mode == 0 && path != null);
                calculate.IsVisible = mode == 1 && ready && !busy;
                calculate.IsEnabled = ready;
                expected.Watermark = mode == 0 && SelectedAlgorithm() == "sha256"
                    ? L("粘贴 SHA-256 摘要或校验清单", "Paste a SHA-256 digest or manifest")
                    : L("粘贴要比较的校验值", "Paste a checksum to compare");
                AutomationProperties.SetName(expected, expected.Watermark ?? "");
            }
            void Invalidate()
            {
                selection++;
                if (busy && Current()) Cancel();
                comparison?.Cancel();
                result = null;
                digest.Text = status.Text = note.Text = "";
                meter.Value = 0;
                Controls();
            }
            async Task Compare()
            {
                comparison?.Cancel();
                status.Text = "";
                string candidate = expected.Text ?? "";
                if (!Current() || result is not { } value || string.IsNullOrWhiteSpace(candidate)) return;
                using var request = comparison = new CancellationTokenSource();
                bool Valid() => Current() && ReferenceEquals(result, value) && !request.IsCancellationRequested;
                try
                {
                    var outcome = await checksums.Compare(value, candidate, request.Token);
                    if (!Valid()) return;
                    status.Text = outcome switch
                    {
                        CheckResult.Match => L("摘要一致", "Matches"),
                        CheckResult.Different => L("摘要不一致", "Does not match"),
                        CheckResult.Ambiguous => L("清单中有多个同名文件。", "Multiple entries have this name."),
                        CheckResult.Missing => L("清单中未找到此文件。", "No entry for this file."),
                        CheckResult.Invalid => L("摘要或清单格式无效。", "Invalid digest or manifest."),
                        _ => ""
                    };
                    status.Foreground = outcome == CheckResult.Match ? w.Accent : w.PendingInk;
                }
                catch (Exception ex) when (ex is not OutOfMemoryException)
                {
                    if (!Valid()) return;
                    status.Foreground = w.PendingInk;
                    status.Text = L("无法比对，请重新校验。", "Cannot compare. Calculate again.");
                }
                finally { if (comparison == request) comparison = null; }
            }
            async Task Verify(string key)
            {
                Invalidate();
                using var input = new ChecksumSession.Input(mode == 0 ? path : null, mode == 1 ? text.Text ?? "" : "");
                await Run(note, token => checksums.Calculate(input, key, percent =>
                    Dispatcher.UIThread.Post(() =>
                    {
                        if (pending?.Token == token && Current()) meter.Value = percent;
                    }), token), value =>
                {
                    input.Verify();
                    result = value;
                    digest.Text = value.Hex;
                    note.Text = L($"{value.Size:N0} 字节", $"{value.Size:N0} bytes");
                    _ = Compare();
                }, active => { busy = active; Controls(); });
            }
            void Start()
            {
                if (!Current() || busy) return;
                if (algorithms.Length == 0) { if (pending == null) checksumPageChanged?.Invoke(); return; }
                if (mode == 1 ? TextFlowView.Composing(text) : path == null) return;
                if (SelectedAlgorithm() is { } key) _ = Verify(key);
            }
            async Task Pick()
            {
                if (!Current() || busy || mode != 0 || SelectedAlgorithm() == null) return;
                int ticket = ++selection;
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
                    if (!Current() || ticket != selection) return;
                    if (chosen == null) throw new IOException();
                    path = chosen;
                    file.Text = Path.GetFileName(path);
                    Start();
                }
                catch (Exception ex) when (ex is not OutOfMemoryException)
                {
                    if (Current() && ticket == selection) note.Text = L("无法打开此文件。", "Cannot open this file.");
                }
            }
            source.SelectionChanged += (_, _) =>
            {
                if (!Current() || source.SelectedIndex is not (0 or 1) || mode == source.SelectedIndex) return;
                lists[mode] = expected.Text ?? "";
                mode = source.SelectedIndex;
                Invalidate();
                changing = true;
                if (algorithms.Length != 0) algorithm.SelectedIndex = selectedAlgorithms[mode];
                changing = false;
                expected.Text = lists[mode];
                Controls();
            };
            algorithm.SelectionChanged += (_, _) =>
            {
                if (!changing && Current() && SelectedAlgorithm() != null && selectedAlgorithms[mode] != algorithm.SelectedIndex)
                {
                    selectedAlgorithms[mode] = algorithm.SelectedIndex;
                    Invalidate();
                }
            };
            Watch(text, () => { if (mode == 1) Invalidate(); });
            Watch(expected, () => { if (Current()) _ = Compare(); });
            body.KeyDown += (_, e) =>
            {
                if (e.Handled || !Current() || e.KeyModifiers != KeyModifiers.Control) return;
                if (mode == 1 && e.Key == Key.Enter && !TextFlowView.Composing(text))
                { e.Handled = true; Start(); }
                if (mode == 0 && e.Key == Key.O) { e.Handled = true; _ = Pick(); }
            };
            checksumPageChanged = () =>
            {
                selection++;
                comparison?.Cancel();
                if (!Current()) return;
                if (algorithms.Length == 0)
                    _ = Run<string[]>(note, checksums.Algorithms, keys =>
                    {
                        algorithms = keys;
                        algorithm.ItemsSource = keys.Select(k => k switch
                        {
                            "sha256" => "SHA-256", "sha512" => "SHA-512", "sha1" => "SHA-1",
                            _ => k.ToUpperInvariant()
                        }).ToArray();
                        algorithm.SelectedIndex = 0;
                        Controls();
                    });
                else _ = Compare();
            };
            Controls();
        }
    }
}
