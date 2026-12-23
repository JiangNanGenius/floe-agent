// SPDX-License-Identifier: MPL-2.0
using Avalonia.Automation;
using Avalonia.Input;
using Avalonia.Platform.Storage;
using System.Globalization;

namespace Floe.Windows;

internal sealed partial class Workbench
{
    private Window? toolboxWindow;

    private async Task OpenToolbox()
    {
        if (toolboxWindow != null || closing || Exiting) return;
        DiscardTemporaryChat();
        CloseTaskBrowser();
        LoadThreads();
        var panel = new ToolboxPane(this);
        toolboxWindow = panel.Window;
        try { await panel.Window.ShowDialog(this); }
        finally { toolboxWindow = null; FocusComposer(); }
    }

    // Each page keeps its own edits only for the lifetime of this window.
    private sealed partial class ToolboxPane
    {
        private readonly Workbench w;
        internal readonly Window Window;
        private readonly ContentControl content = new();
        private readonly List<(string Icon, string Title, Button Navigation, StackPanel Body)> pages = [];
        private readonly StackPanel rail = new() { Spacing = 4, Margin = new(12, 22) };
        private readonly TextBlock heading;
        private int selected = -1;
        private CancellationTokenSource? pending;
        private bool closed;
        private Action? onCancel;
        private TextBox quantity = null!;

        private string L(string zh, string en) => w.T(zh, en);
        private static T Named<T>(T control, string id, string name) where T : Control
        {
            AutomationProperties.SetName(control, name);
            AutomationProperties.SetAutomationId(control, "tool." + id);
            return control;
        }

        internal ToolboxPane(Workbench owner)
        {
            w = owner;
            Window = w.Dialog(L("空间", "Space"), new Border(), 840, 632);
            Window.MinWidth = 690; Window.MinHeight = 480;
            var root = GridOf("192,*");
            Place(root, new Border { Background = w.PanelColor, Child = new ScrollViewer { Content = rail } });
            var title = w.Text(L("工具箱", "Toolbox"), 19, true);
            title.Margin = new(12, 0, 0, 16);
            rail.Children.Add(title);
            var main = Place(root, GridOf("*", "Auto,*"), 1);
            heading = Place(main, w.Text("", 21, true));
            heading.Margin = new(24, 23, 24, 15);
            Place(main, new ScrollViewer { Content = content }, 0, 1);
            Window.Content = root;
            Calculator(Page("calc", L("计算器", "Calculator")));
            Units(Page("units", L("单位换算", "Unit converter")));
            TextTools(Page("json", L("JSON 格式化", "JSON formatter")), true);
            TextTools(Page("codec", L("文本编码", "Text encoding")), false);
            Checksum(Page("checkfile", L("文件校验", "Checksum")));
            Qr(Page("qr", L("二维码", "QR code")));
            Navigate(0);
            Window.KeyDown += (_, e) =>
            {
                if (!e.Handled && e.Key == Key.Escape) { e.Handled = true; Window.Close(); }
            };
            Window.Closed += (_, _) => { closed = true; Cancel(); };
        }

        private StackPanel Page(string icon, string title)
        {
            int index = pages.Count;
            var button = Named(w.Do(title, () => Navigate(index)), icon, title);
            var body = new StackPanel { Margin = new(24, 3, 24, 24), Spacing = 12 };
            pages.Add((icon, title, button, body));
            rail.Children.Add(button);
            return body;
        }

        private void Navigate(int index)
        {
            if (index == selected) return;
            Cancel();
            selected = index;
            for (int i = 0; i < pages.Count; i++)
            {
                var page = pages[i];
                w.NavStyle(page.Navigation, page.Icon, page.Title, i == index);
            }
            heading.Text = pages[index].Title;
            content.Content = pages[index].Body;
            (content.Parent as ScrollViewer)?.ScrollToHome();
        }

        private void Cancel()
        {
            var active = pending;
            pending = null;
            active?.Cancel();
            var callback = onCancel;
            onCancel = null;
            callback?.Invoke();
        }

        private async Task Run<TResult>(TextBlock note, Func<CancellationToken, Task<TResult>> execute, Action<TResult> accept, Action<bool>? busy = null)
        {
            Cancel();
            using var source = pending = new CancellationTokenSource();
            busy?.Invoke(true);
            onCancel = () => { note.Text = ""; busy?.Invoke(false); };
            note.Text = L("正在处理…", "Working…");
            try
            {
                var result = await Task.Run(() => execute(source.Token), source.Token);
                if (source != pending || closed) return;
                note.Text = "";
                accept(result);
            }
            catch (Exception ex) when (ex is not OutOfMemoryException)
            {
                if (source == pending && !closed) note.Text = ex is ToolboxError error ? error.Display(w.prefs.Chinese) :
                    L("操作未完成，请检查输入后重试。", "Could not finish. Check the input and retry.");
            }
            finally
            {
                if (pending == source) { pending = null; onCancel = null; busy?.Invoke(false); }
            }
        }

        private TextBox Editor(string id, string label, bool multiline = false)
        {
            var box = Named(new TextBox { Watermark = label, AcceptsReturn = multiline,
                TextWrapping = multiline ? TextWrapping.Wrap : TextWrapping.NoWrap,
                ClearSelectionOnLostFocus = false,
                MinHeight = multiline ? 136 : 40, MaxHeight = multiline ? 180 : 44,
                CornerRadius = new(9), Padding = new(12, 8) }, id, label);
            return box;
        }

        private static void Watch(TextBox box, Action changed)
        {
            box.PropertyChanged += (_, e) => { if (e.Property == TextBox.TextProperty) changed(); };
        }

        private static void OnEnter(TextBox box, Action go)
        {
            box.KeyDown += (_, e) =>
            {
                if (e.Key == Key.Enter && !e.Handled) { e.Handled = true; go(); }
            };
        }

        private TextBlock Note(StackPanel body)
        {
            var note = w.Text("", 13);
            note.Foreground = w.Muted;
            note.IsVisible = false;
            note.PropertyChanged += (_, e) => { if (e.Property == TextBlock.TextProperty) note.IsVisible = !string.IsNullOrEmpty(note.Text); };
            body.Children.Add(note);
            return note;
        }

        private Button Action(string id, string title, Action action, bool primary = false) =>
            Named(w.Do(title, action, primary), id, title);

        private Button Copy(Func<string> value, TextBlock note)
        {
            var title = L("复制", "Copy");
            return Named(w.ButtonOf(title, async () =>
            {
                var original = value();
                if (original.Length == 0 || Window.Clipboard == null) return;
                try { await Window.Clipboard.SetTextAsync(original); }
                catch { if (original == value()) note.Text = L("复制失败，请重试。", "Could not copy. Try again."); }
            }), "copy", title);
        }

        private void Calculator(StackPanel body)
        {
            var input = Editor("expression", L("输入算式", "Enter an expression"));
            input.FontSize = 17;
            var angle = Named(new ComboBox { ItemsSource = new[] { "DEG", "RAD" }, SelectedIndex = 0,
                MinWidth = 86, VerticalAlignment = VerticalAlignment.Center }, "angle", L("角度单位", "Angle unit"));
            var head = GridOf("*,Auto");
            Place(head, input).Margin = new(0, 0, 10, 0);
            Place(head, angle, 1);
            body.Children.Add(head);
            var result = Named(w.Text("", 23, true), "answer", L("计算结果", "Result"));
            var output = GridOf("*,Auto,Auto");
            Place(output, result);
            body.Children.Add(w.Box(output, w.PanelColor, 10));
            var error = Note(body);
            var copy = Place(output, Copy(() => result.Text ?? "", error), 1);
            string? raw = null;
            var use = Place(output, Action("convert", L("带入换算", "Convert"), () =>
            {
                if (raw == null) return;
                quantity.Text = raw;
                Navigate(1);
                quantity.Focus();
            }), 2);
            void Reset() { raw = null; result.Text = ""; error.Text = ""; copy.IsEnabled = use.IsEnabled = false; }
            Watch(input, Reset);
            angle.SelectionChanged += (_, _) => Reset();
            Reset();
            var history = new StackPanel { Spacing = 2 };
            void Calculate()
            {
                Reset();
                try
                {
                    string expression = input.Text ?? "";
                    double value = ToolboxMath.Evaluate(expression, angle.SelectedIndex == 1);
                    raw = value.ToString("R", CultureInfo.InvariantCulture);
                    result.Text = ToolboxMath.Show(value);
                    copy.IsEnabled = use.IsEnabled = true;
                    int unit = angle.SelectedIndex;
                    var prior = w.Do("", () => { angle.SelectedIndex = unit; input.Text = expression; input.Focus(); });
                    prior.Content = w.Single(expression + "  =  " + result.Text, 13);
                    prior.HorizontalContentAlignment = HorizontalAlignment.Left;
                    Hint(prior, L("复用算式", "Reuse expression"));
                    history.Children.Insert(0, prior);
                    if (history.Children.Count > 12) history.Children.RemoveAt(12);
                }
                catch (ToolboxError ex) { error.Text = ex.Display(w.prefs.Chinese); }
            }
            OnEnter(input, Calculate);
            var pad = GridOf("*,*,*,*,*,*", "Auto,Auto,Auto,Auto,Auto");
            string[] keys = ["(", ")", "^", "√", "⌫", "C", "sin", "7", "8", "9", "÷", "π",
                "cos", "4", "5", "6", "×", "log", "tan", "1", "2", "3", "−", "ln", "exp", "0", ".", "e", "+", "="];
            for (int n = 0; n < keys.Length; n++)
            {
                string key = keys[n];
                var b = Place(pad, w.Do(key, () =>
                {
                    if (key == "=") { Calculate(); return; }
                    input.Focus();
                    if (key == "C") { input.Text = ""; return; }
                    if (key == "⌫")
                    {
                        if (string.IsNullOrEmpty(input.SelectedText) && input.CaretIndex > 0)
                        {
                            int end = input.CaretIndex;
                            input.SelectionStart = end - (end > 1 && char.IsLowSurrogate(input.Text![end - 1]) ? 2 : 1);
                            input.SelectionEnd = end;
                        }
                        input.SelectedText = "";
                        return;
                    }
                    input.SelectedText = key == "√" ? "sqrt(" : key.Length > 1 ? key + "(" : key;
                }, key == "="), n % 6, n / 6);
                b.Margin = new(3); b.Height = 42; b.HorizontalAlignment = HorizontalAlignment.Stretch;
                if (key != "=") b.Background = w.PanelColor;
                if (key is "C" or "⌫" or "=") Hint(b, key == "C" ? L("清空", "Clear") :
                    key == "⌫" ? L("退格", "Backspace") : L("计算", "Calculate"));
            }
            body.Children.Add(pad);
            body.Children.Add(history);
        }

        private void Units(StackPanel body)
        {
            var groups = ToolboxMath.Groups;
            var type = Named(new ComboBox { ItemsSource = groups.Select(g => L(g.Zh, g.En)).ToArray(),
                SelectedIndex = 0, HorizontalAlignment = HorizontalAlignment.Stretch }, "category", L("类别", "Category"));
            body.Children.Add(type);
            quantity = Editor("amount", L("数值", "Value"));
            var from = Named(new ComboBox { MinWidth = 112 }, "from", L("原单位", "From"));
            var to = Named(new ComboBox { MinWidth = 112 }, "to", L("目标单位", "To"));
            var result = Editor("converted", L("换算结果", "Result"));
            result.IsReadOnly = true;
            var grid = GridOf("*,Auto", "Auto,Auto,Auto");
            Place(grid, quantity).Margin = Place(grid, result, 0, 2).Margin = new(0, 0, 10, 0);
            Place(grid, from, 1);
            Place(grid, to, 1, 2);
            var swap = Place(grid, Action("swap", L("互换单位", "Swap units"), () =>
                (from.SelectedIndex, to.SelectedIndex) = (to.SelectedIndex, from.SelectedIndex)), 1, 1);
            swap.Margin = new(0, 6);
            body.Children.Add(grid);
            var note = Note(body);
            var copy = Copy(() => result.Text ?? "", note);
            body.Children.Add(copy);
            void Update()
            {
                result.Text = note.Text = "";
                copy.IsEnabled = false;
                if (string.IsNullOrWhiteSpace(quantity.Text) || type.SelectedIndex < 0 ||
                    from.SelectedItem is not ToolboxMath.Unit a || to.SelectedItem is not ToolboxMath.Unit b) return;
                try
                {
                    result.Text = ToolboxMath.Show(ToolboxMath.ConvertValue(quantity.Text, groups[type.SelectedIndex], a, b));
                    copy.IsEnabled = true;
                }
                catch (ToolboxError ex) { note.Text = ex.Display(w.prefs.Chinese); }
            }
            void Pick()
            {
                if (type.SelectedIndex < 0) return;
                from.ItemsSource = to.ItemsSource = groups[type.SelectedIndex].Units;
                from.SelectedIndex = 0;
                to.SelectedIndex = 1;
                Update();
            }
            Watch(quantity, Update);
            from.SelectionChanged += (_, _) => Update();
            to.SelectionChanged += (_, _) => Update();
            type.SelectionChanged += (_, _) => Pick();
            Pick();
        }
    }
}
