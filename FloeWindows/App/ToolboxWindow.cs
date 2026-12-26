// SPDX-License-Identifier: MPL-2.0
using Avalonia.Automation;
using Avalonia.Input;
using Avalonia.Platform.Storage;
using System.Globalization;
using System.Net.NetworkInformation;

namespace Floe.Windows;

internal sealed partial class Workbench
{
    private Window? toolboxWindow;
    private static string ToolboxIcon(string key) => key switch
    {
        "timer"=>"schedule", "photoMeasure"=>"expand", "scanner"=>"folder", "wifi"=>"link", _=>key
    };

    private async Task OpenToolbox(int index)
    {
        if (toolboxWindow != null || closing || Exiting || (index==9 && !OperatingSystem.IsWindows()) ||
            (index is 0 or 1 && !ToolboxMath.Capability.Available) || (index==7 && !PhotoSession.Available) ||
            (index==4 && !ChecksumSession.Capability.Available) || (index==8 && !ScanSession.Available)) return;
        DiscardTemporaryChat();
        CloseTaskBrowser();
        LoadThreads();
        var panel = new ToolboxPane(this,index);
        toolboxWindow = panel.Window;
        try { await panel.Window.ShowDialog(this); }
        finally { toolboxWindow = null; }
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

        internal ToolboxPane(Workbench owner,int index)
        {
            w = owner;
            Window = w.Dialog(L("工具箱", "Toolbox"), new Border(), 840, 632);
            Window.MinWidth = 690; Window.MinHeight = 480;
            var root = GridOf("192,*");
            Place(root, new Border { Background = w.PanelColor, Child = new ScrollViewer { Content = rail } });

            var main = Place(root, GridOf("*", "Auto,*"), 1);
            heading = Place(main, w.Text("", 21, true));
            heading.Margin = new(24, 23, 24, 15);
            Place(main, new ScrollViewer { Content = content }, 0, 1);
            Window.Content = root;
            Calculator(Page("calc", L("计算器", "Calculator")));
            Units(Page("units", L("单位换算", "Unit converter")));
            pages[0].Navigation.IsVisible=pages[1].Navigation.IsVisible=ToolboxMath.Capability.Available;
            TextTools(Page("json", L("JSON 格式化", "JSON formatter")), true);
            TextTools(Page("codec", L("文本编码", "Text encoding")), false);
            Checksum(Page("checkfile", L("文件校验", "Checksum")));
            pages[4].Navigation.IsVisible = ChecksumSession.Capability.Available;
            if (!pages[4].Navigation.IsVisible) _ = CheckSupport();
            async Task CheckSupport()
            {
                if (await ChecksumSession.Capability.Check() && !closed) pages[4].Navigation.IsVisible = true;
            }
            Qr(Page("qr", L("二维码", "QR code")));
            if (File.Exists(EffortBinding.Host)) Timers(Page("timer",L("秒表与倒计时","Stopwatch and timers")));
            if (PhotoSession.Available) Photos(Page("photoMeasure",L("图片比例测量","Photo measure")));
            if (ScanSession.Available) Scanner(Page("scanner",L("图片转 PDF","Images to PDF")));
            if (OperatingSystem.IsWindows()) WiFi(Page("wifi",L("Wi-Fi 诊断","Wi-Fi diagnostics")));
            // Optional pages can be absent. The directory IDs stay fixed.
            Navigate(index switch
            {
                8 => pages.FindIndex(page => page.Icon=="scanner"),
                9 => pages.FindIndex(page => page.Icon=="wifi"),
                _ => index
            });
            Window.KeyDown += (_, e) =>
            {
                if (!e.Handled && e.Key == Key.Escape) { e.Handled = true; Window.Close(); }
            };
            Window.Closed += async (_, _) =>
            {
                closed = true;
                Cancel();
                wifiPageChanged?.Invoke();
                checksumPageChanged?.Invoke();
                try { await Task.WhenAll(math.DisposeAsync().AsTask(), checksums.DisposeAsync().AsTask()); }
                catch (Exception ex) when (ex is IOException or InvalidOperationException or System.ComponentModel.Win32Exception) { }
            };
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
            if (index < 0 || index >= pages.Count || timerLeaving) return;
            if (bindingImage) { afterImage=index; return; }
            if (index == selected) return;
            Cancel();
            selected = index;
            for (int i = 0; i < pages.Count; i++)
            {
                var page = pages[i];
                w.NavStyle(page.Navigation, ToolboxIcon(page.Icon), page.Title, i == index);
            }
            heading.Text = pages[index].Title;
            content.Content = pages[index].Body;
            (content.Parent as ScrollViewer)?.ScrollToHome();
            timerPageChanged?.Invoke();
            photoPageChanged?.Invoke();
            scanPageChanged?.Invoke();
            qrPageChanged?.Invoke();
            checksumPageChanged?.Invoke();
            wifiPageChanged?.Invoke();
            if (selected==1) enterUnits?.Invoke();
        }

        private Action? wifiPageChanged;

        private void WiFi(StackPanel body)
        {
            wifiPageChanged = () =>
            {
                body.Children.Clear();
                if (closed || content.Content != body) return;
                var rows = new StackPanel { Spacing = 8 };
                bool Current() => !closed && !timerLeaving && content.Content == body && body.Children.Contains(rows);
                body.Children.Add(w.Text(L("手动读取本机无线接口。链路速率不代表上网速度。",
                    "Read wireless adapter status on demand. Link speed is not internet speed.")));
                var actions = Row();
                body.Children.Add(actions);
                var note = Note(body);
                body.Children.Add(rows);
                var read = Action("wifi.read", L("读取状态","Read status"), Read, true);
                read.Click += (_, _) =>
                {
                    if (!Current() || Program.Smoke) return;
                    string refresh = L("刷新","Refresh");
                    read.Content = refresh;
                    AutomationProperties.SetName(read, refresh);
                };
                actions.Children.Add(read);
                actions.Children.Add(Action("wifi.settings", L("打开 Wi-Fi 设置","Open Wi-Fi settings"), OpenSettings));

                void Read()
                {
                    if (!Current() || !actions.IsEnabled || !OperatingSystem.IsWindows() || Program.Smoke) return;
                    rows.Children.Clear();
                    _ = Run(note, token => Task.FromResult(ReadWiFi(token)), items =>
                    {
                        if (!Current()) return;
                        if (items.Count == 0)
                            note.Text = L("未找到无线接口。","No wireless adapters found.");
                        foreach (var (state, speed) in items)
                        {
                            int number = rows.Children.Count + 1;
                            string status = state switch
                            {
                                OperationalStatus.Up => L("已连接","Connected"),
                                OperationalStatus.Down or OperationalStatus.LowerLayerDown => L("未连接","Not connected"),
                                _ => L("状态不可用","Status unavailable")
                            };
                            string label = L($"无线接口 {number} · {status}", $"Wireless adapter {number} · {status}");
                            if (state == OperationalStatus.Up)
                            {
                                string rate = speed is long value ? $"{value:N0} bit/s" : "—";
                                label += "\n" + L($"链路速率：{rate}", $"Link speed: {rate}");
                            }
                            rows.Children.Add(w.Box(w.Text(label), w.PanelColor));
                        }
                    }, busy => actions.IsEnabled = !busy);
                }

                void OpenSettings()
                {
                    if (!Current() || !actions.IsEnabled || !OperatingSystem.IsWindows() || Program.Smoke) return;
                    try
                    {
                        using var settings = System.Diagnostics.Process.Start(
                            new System.Diagnostics.ProcessStartInfo("ms-settings:network-wifi")
                            { UseShellExecute = true, ErrorDialog = false });
                    }
                    catch (Exception ex) when (ex is not OutOfMemoryException)
                    {
                        note.Text = L("无法打开 Wi-Fi 设置。请从 Windows 设置中打开。", "Open Wi-Fi manually in Windows Settings.");
                    }
                }
            };
        }

        // Keep only the state and reported speed of each interface in this snapshot.
        private static List<(OperationalStatus State, long? Speed)> ReadWiFi(CancellationToken token)
        {
            var items = new List<(OperationalStatus, long?)>();
            try
            {
                token.ThrowIfCancellationRequested();
                foreach (var adapter in NetworkInterface.GetAllNetworkInterfaces())
                {
                    token.ThrowIfCancellationRequested();
                    if (adapter.NetworkInterfaceType != NetworkInterfaceType.Wireless80211) continue;
                    var state = adapter.OperationalStatus;
                    long? speed = null;
                    if (state == OperationalStatus.Up)
                    {
                        try
                        {
                            long bits = adapter.Speed;
                            if (bits > 0 && bits != long.MaxValue && bits != uint.MaxValue) speed = bits;
                        }
                        catch (NotSupportedException) { /* Keep the reported state without a rate. */ }
                    }
                    items.Add((state, speed));
                }
                return items;
            }
            catch (OperationCanceledException) { throw; }
            catch (Exception ex) when (ex is UnauthorizedAccessException or System.Security.SecurityException or
                System.ComponentModel.Win32Exception { NativeErrorCode: 5 or 10013 })
            {
                throw new ToolboxError("系统拒绝读取无线接口状态。","Windows denied access to wireless adapter status.");
            }
            catch (Exception ex) when (ex is not OutOfMemoryException)
            {
                throw new ToolboxError("暂时无法读取无线接口状态，请刷新重试。","Wireless adapter status is unavailable. Try refreshing.");
            }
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
            return Named(w.ButtonOf(title, () => CopyValue(value, note)), "copy", title);
        }

        private async Task CopyValue(Func<string> value, TextBlock note)
        {
            var original = value();
            if (original.Length == 0 || Window.Clipboard == null) return;
            try { await Window.Clipboard.SetTextAsync(original); }
            catch { if (original == value()) note.Text = L("复制失败，请重试。", "Could not copy. Try again."); }
        }

        private readonly ToolboxMath math = new();
        private Action? enterUnits;
        private string NumberLocale => CultureInfo.CurrentCulture.NumberFormat.NumberDecimalSeparator==","
            ? "de_DE" : L("zh_CN","en_US");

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
            bool calculating = false;
            bool Current() => !closed && !timerLeaving && content.Content==body && !TextFlowView.Composing(input);
            var use = Place(output, Action("convert", L("带入换算", "Convert"), () =>
            {
                if (raw == null || !Current()) return;
                quantity.Text = raw;
                Navigate(1);
                quantity.Focus();
            }), 2);
            void Reset()
            {
                if (content.Content==body && calculating) Cancel();
                raw = null;
                result.Text = error.Text = "";
                copy.IsEnabled = use.IsEnabled = false;
            }
            Watch(input, Reset);
            angle.SelectionChanged += (_, _) => Reset();
            Reset();
            var history = new StackPanel { Spacing = 2 };
            var clear = Action("history.clear", L("清空历史", "Clear history"), () =>
            {
                if (content.Content!=body || closed) return;
                if (calculating) Cancel();
                history.Children.Clear();
            });
            clear.IsVisible = false;
            clear.Click += (_, _) => clear.IsVisible = false;
            void Calculate()
            {
                if (!Current() || calculating) return;
                Reset();
                string expression = input.Text ?? "";
                bool radians = angle.SelectedIndex==1;
                string locale = NumberLocale;
                _ = Run(error, token => math.Evaluate(expression,radians,locale,token), answer =>
                {
                    if (!Current()) return;
                    raw = answer.Input;
                    result.Text = answer.Result;
                    copy.IsEnabled = use.IsEnabled = true;
                    Button? prior = null;
                    prior = Action("history.use", L("复用算式", "Reuse expression"), () =>
                    {
                        if (!Current() || prior==null || !history.Children.Contains(prior)) return;
                        Reset();
                        input.Text = answer.Expression;
                        input.CaretIndex = answer.Expression.Length;
                        input.Focus();
                        Calculate();
                    });
                    string line = answer.Expression + " = " + answer.Result;
                    var copyLine = new MenuItem { Header = L("复制", "Copy") };
                    copyLine.Click += async (_, _) => await CopyValue(
                        () => Current() && history.Children.Contains(prior) ? line : "", error);
                    prior.ContextMenu = new ContextMenu { Items = { copyLine } };
                    prior.Content = w.Single(line, 13);
                    AutomationProperties.SetName(prior, L("复用算式 ", "Reuse expression ") + line);
                    prior.HorizontalContentAlignment = HorizontalAlignment.Left;
                    history.Children.Insert(0, prior);
                    if (history.Children.Count > 12) history.Children.RemoveAt(12);
                    clear.IsVisible = true;
                }, active => calculating = active);
            }
            body.KeyDown += (_, e) =>
            {
                if (e.Handled || e.Key!=Key.Enter || !Current()) return;
                if (e.KeyModifiers!=KeyModifiers.Control && (e.KeyModifiers!=KeyModifiers.None || e.Source!=input)) return;
                e.Handled = true;
                Calculate();
            };

            void ToggleSign()
            {
                string text=input.Text??"";
                if (text.Length>1024) return;
                // Treat a signed exponent as part of one number. Never delete the
                // binary operator between two numbers while toggling the sign.
                int end=Math.Max(input.SelectionStart,input.SelectionEnd);
                var number=System.Text.RegularExpressions.Regex.Match(text[..end],
                    @"(?:[0-9]+(?:[.,][0-9]*)?|[.,][0-9]+)(?:[eE][+-]?[0-9]+)?\z");
                if (!number.Success) return;
                int start=number.Index;
                if (input.SelectionStart!=input.SelectionEnd && Math.Min(input.SelectionStart,input.SelectionEnd)!=start) return;
                bool negative=start>0 && (text[start-1] is '-' or '−') &&
                    (start==1 || "+-−*/×÷(^".Contains(text[start-2]));
                input.SelectionStart=negative?start-1:start;
                input.SelectionEnd=start;
                input.SelectedText=negative?"":"-";
                input.CaretIndex=end+(negative?-1:1);
            }

            var pad = GridOf("*,*,*,*,*", "Auto,Auto,Auto,Auto,Auto,Auto,Auto");
            string[] keys = ["C","⌫","(",")","^","sin","cos","tan","√","π",
                "ln","log","x²","e","±","7","8","9","÷","×","4","5","6","+","−",
                "1","2","3","0",".","exp","="];
            for (int n = 0; n < keys.Length; n++)
            {
                string key = keys[n];
                var b = Place(pad, w.Do(key, () =>
                {
                    if (!Current()) return;
                    if (key == "=") { Calculate(); return; }
                    input.Focus();
                    if (key == "C") { input.Text = ""; return; }
                    if (key == "±") { ToggleSign(); return; }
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
                    input.SelectedText = key switch
                    {
                        "√" => "sqrt(", "x²" => "^2", "." when NumberLocale=="de_DE" => ",",
                        _ => key.Length>1 ? key+"(" : key
                    };
                }, key == "="), n % 5, n / 5);
                b.Margin = new(3); b.Height = 42; b.HorizontalAlignment = HorizontalAlignment.Stretch;
                if (key=="=") Grid.SetColumnSpan(b,4);
                else b.Background = w.PanelColor;
                AutomationProperties.SetAutomationId(b,"tool.key."+key);
                if (key is "C" or "⌫" or "=" or "x²" or "±") Hint(b, key switch
                {
                    "C"=>L("清空","Clear"), "⌫"=>L("退格","Backspace"), "±"=>L("切换正负号","Toggle sign"),
                    "x²"=>L("平方","Square"), _=>L("计算 (Ctrl+Enter)","Calculate (Ctrl+Enter)")
                });
            }
            body.Children.Add(pad);
            body.Children.Add(clear);
            body.Children.Add(history);
        }

        private void Units(StackPanel body)
        {
            ToolboxMath.Group[] groups=[];
            var type = Named(new ComboBox { HorizontalAlignment = HorizontalAlignment.Stretch }, "category", L("类别", "Category"));
            body.Children.Add(type);
            quantity = Editor("amount", L("数值", "Value"));
            quantity.Text="1";
            var from = Named(new ComboBox { MinWidth = 112 }, "from", L("原单位", "From"));
            var to = Named(new ComboBox { MinWidth = 112 }, "to", L("目标单位", "To"));
            var result = Editor("converted", L("换算结果", "Result"));
            result.IsReadOnly = true;
            var grid = GridOf("*,Auto", "Auto,Auto,Auto");
            Place(grid, quantity).Margin = Place(grid, result, 0, 2).Margin = new(0, 0, 10, 0);
            Place(grid, from, 1);
            Place(grid, to, 1, 2);
            bool adjusting=false;
            body.Children.Add(grid);
            var precision = Named(new ComboBox { ItemsSource=Enumerable.Range(0,7).ToArray(), SelectedIndex=2,
                MinWidth=86 }, "precision",L("小数位","Decimals"));
            var controls=GridOf("Auto,Auto,*,Auto");
            Place(controls,w.Text(L("小数位","Decimals"),14)).Margin=new(0,8,10,0);
            Place(controls,precision,1);
            body.Children.Add(controls);
            var equation = Named(w.Text("",14),"equation",L("换算等式","Conversion"));
            body.Children.Add(equation);
            var note = Note(body);
            var copy = Place(controls,Copy(() => result.Text ?? "", note),3);
            copy.IsEnabled=false;
            var retry=Action("units.retry",L("重试","Try again"),()=>enterUnits?.Invoke());
            retry.IsVisible=false;
            body.Children.Add(retry);
            var swap = Place(grid, Action("swap", L("互换单位", "Swap units"), () =>
            {
                if (!Visible() || from.SelectedIndex<0 || to.SelectedIndex<0) return;
                adjusting=true;
                (from.SelectedIndex,to.SelectedIndex)=(to.SelectedIndex,from.SelectedIndex);
                adjusting=false;
                Update();
            }), 1, 1);
            swap.Margin = new(0, 6);
            bool Visible()=>!closed && !timerLeaving && content.Content==body;
            void Update()
            {
                if (adjusting || !Visible() || groups.Length==0) return;
                Cancel();
                result.Text = equation.Text = note.Text = "";
                copy.IsEnabled = false;
                string text=quantity.Text??"";
                if (string.IsNullOrWhiteSpace(text) || TextFlowView.Composing(quantity) ||
                    type.SelectedIndex<0 || type.SelectedIndex>=groups.Length || precision.SelectedIndex<0 ||
                    from.SelectedItem is not ToolboxMath.Unit a || to.SelectedItem is not ToolboxMath.Unit b) return;
                string category=groups[type.SelectedIndex].Category;
                string locale=NumberLocale;
                int digits=precision.SelectedIndex;
                _=Run(note,async token=>
                {
                    await Task.Delay(75,token);
                    return await math.ConvertValue(text,category,a.Id,b.Id,digits,locale,token);
                },answer=>
                {
                    if (!Visible() || TextFlowView.Composing(quantity)) return;
                    result.Text=answer.Result;
                    equation.Text=answer.Equation;
                    copy.IsEnabled=true;
                });
            }
            void Pick()
            {
                if (adjusting || type.SelectedIndex<0 || type.SelectedIndex>=groups.Length) return;
                adjusting=true;
                from.ItemsSource=to.ItemsSource=groups[type.SelectedIndex].Units;
                from.SelectedIndex=0;
                to.SelectedIndex=1;
                adjusting=false;
                Update();
            }
            string Title(ToolboxMath.Group g)=>g.Category switch
            {
                "length"=>L("长度","Length"),"area"=>L("面积","Area"),"volume"=>L("体积","Volume"),
                "temperature"=>L("温度","Temperature"),"pressure"=>L("压力","Pressure"),
                "mass"=>L("质量","Mass"),"speed"=>L("速度","Speed"),"time"=>L("时间","Time"),
                "dataSize"=>L("数据容量","Data size"), _=>g.Category
            };
            void Load()
            {
                if (!Visible()) return;
                if (groups.Length!=0) { Update(); return; }
                retry.IsVisible=false;
                _=Run(note,token=>math.Groups(token),data=>
                {
                    if (!Visible()) return;
                    groups=data;
                    adjusting=true;
                    type.ItemsSource=groups.Select(Title).ToArray();
                    type.SelectedIndex=0;
                    adjusting=false;
                    Pick();
                },busy=>retry.IsVisible=!busy && Visible() && groups.Length==0);
            }
            Watch(quantity, Update);
            from.SelectionChanged += (_, _) => Update();
            to.SelectionChanged += (_, _) => Update();
            type.SelectionChanged += (_, _) => Pick();
            precision.SelectionChanged += (_, _) => Update();
            enterUnits=Load;
        }
    }
}
