// SPDX-License-Identifier: MPL-2.0
using Avalonia.VisualTree;
using System.Text.Json.Nodes;
using Avalonia.Automation;
using Avalonia.Input;
using Avalonia.Interactivity;
using Avalonia.LogicalTree;

namespace Floe.Windows;

internal sealed partial class Workbench
{
    private static async Task PressDesktopButton(Button button)
    {
        button.BringIntoView();
        await Task.Delay(150);
        if (!button.IsEffectivelyVisible || !button.IsEnabled) throw new InvalidOperationException("Inactive action");
        var window = (Window)TopLevel.GetTopLevel(button)!;
        var center = button.TranslatePoint(new Rect(button.Bounds.Size).Center, window)!.Value;
        var hit = window.InputHitTest(center);
        if (hit != button && (hit as Control)?.FindLogicalAncestorOfType<Button>() != button &&
            button.GetVisualDescendants().All(x => x != hit)) throw new InvalidDataException("Hit test missed " + AutomationProperties.GetName(button) +
                " at " + center + " (" + hit?.GetType().Name + ")");
        var pointer = new Pointer(Avalonia.Input.Pointer.GetNextFreeId(), PointerType.Mouse, true);
        button.RaiseEvent(new PointerPressedEventArgs(button, pointer, window, center, 1,
            new PointerPointProperties(RawInputModifiers.LeftMouseButton, PointerUpdateKind.LeftButtonPressed), KeyModifiers.None));
        button.RaiseEvent(new PointerReleasedEventArgs(button, pointer, window, center, 2,
            new PointerPointProperties(RawInputModifiers.None, PointerUpdateKind.LeftButtonReleased), KeyModifiers.None, MouseButton.Left));
        pointer.Dispose();
    }

    private async Task CheckToolbox(bool zh, Action<string, Window?> capture)
    {
        if (!Program.Smoke) throw new InvalidOperationException();
        prefs.Chinese = zh; prefs.Theme = zh ? "Light" : "Dark";
        Program.ApplyTheme(prefs);
        LayoutApp();
        string suffix = zh ? "-zh" : "-en";
        var log = new List<string>();
        void Require(bool valid, string name)
        {
            if (!valid) throw new InvalidDataException(name);
            log.Add("PASS " + name);
        }
        async Task Wait(string phase, Func<bool> condition)
        {
            for (var i = 0; !condition(); i++)
            {
                if (i == 400) throw new TimeoutException(phase);
                await Task.Delay(25);
            }
            await Dispatcher.UIThread.InvokeAsync(() => { }, DispatcherPriority.Background);
        }
        Task Pointer(Button button) => PressDesktopButton(button);
        await Task.Delay(350);
        input.Text = "Keep this draft";
        capture("space" + suffix, this);
        await Pointer(this.GetLogicalDescendants().OfType<Button>().Single(b => AutomationProperties.GetAutomationId(b) == "sidebar.space"));
        await Wait("space", () => inSpace);
        Button PageAction(string key) => this.GetLogicalDescendants().OfType<Button>()
            .Single(b => AutomationProperties.GetAutomationId(b) == key);
        await Pointer(PageAction("space.tools"));
        await Wait("calculator available", () => PageAction("space.calc").IsVisible);
        await Pointer(PageAction("space.calc"));
        await Wait("calculator", () => toolboxWindow?.IsVisible == true);
        var win = toolboxWindow!;
        if (!zh) { win.Width = win.MinWidth; win.Height = win.MinHeight; }
        T Get<T>(string name) where T : Control => win.GetLogicalDescendants().OfType<T>()
            .Single(b => AutomationProperties.GetAutomationId(b) == "tool." + name);
        Task Click(string id) => Pointer(Get<Button>(id));
        TextBox Box(string id) => Get<TextBox>(id);
        await Task.Delay(240);

        var calc = Box("expression");
        calc.Text = "2+3*4";
        calc.RaiseEvent(new KeyEventArgs { RoutedEvent = KeyDownEvent, Key = Key.Enter });
        await Wait("evaluate", () => Get<TextBlock>("answer").Text == "14");
        Require(Get<TextBlock>("answer").Text == "14", "evaluate on Enter");
        await Task.Delay(200);
        capture("calculator" + suffix, win);
        await Click("convert");
        Require(Box("amount").Text == "14", "send result to converter");
        await Wait("load units", () => Get<ComboBox>("category").SelectedIndex == 0);
        void SelectUnit(string id, string unit)
        {
            var picker = Get<ComboBox>(id);
            picker.SelectedItem = picker.Items.OfType<ToolboxMath.Unit>().Single(u => u.Id == unit);
        }
        Get<ComboBox>("category").SelectedIndex = 7;
        SelectUnit("from", "h");
        SelectUnit("to", "min");
        Box("amount").Text = "1.5";
        await Wait("convert to 90", () => Box("converted").Text == "90");
        Require(Box("converted").Text == "90", "1.5 hours to minutes");
        await Task.Delay(200);
        capture("units" + suffix, win);
        Get<ComboBox>("category").SelectedIndex = 8;
        SelectUnit("from", "MiB");
        SelectUnit("to", "B");
        Box("amount").Text = "1";
        await Wait("convert to 1048576", () => Box("converted").Text == "1048576");
        Require(Box("converted").Text == "1048576", "MiB in bytes");
        SelectUnit("from", "MB");
        await Wait("convert to 1000000", () => Box("converted").Text == "1000000");
        Require(Box("converted").Text == "1000000", "MB in bytes");
        await Click("json");
        Box("input").Text = """{"b":1,"a":true}""";
        await Click("Sort");
        await Wait("JSON sorted", () => Box("output").Text?.Contains("true") == true);
        Require(Box("output").Text == """{"a":true,"b":1}""", "sort keys without adding indentation");
        const string broken = "{\n\"中文\": ]\n}";
        Box("input").Text = broken;
        Require(Box("output").Text == "" && !Get<Button>("copy").IsEnabled, "changed JSON invalidates result immediately");
        await Click("Format");
        await Wait("line and column", () => Get<TextBlock>("message").Text?.Contains("7") == true);
        Require(Box("input").Text == broken && Box("output").Text == "", "invalid JSON retains input");
        capture("json-error" + suffix, win);
        Box("input").Text = "[" + string.Join(",", Enumerable.Repeat("1",6000)) + "]";
        Get<Button>("Format").RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
        Box("input").Text = "{}";
        await Task.Delay(200);
        Require(Box("output").Text == "" && Box("input").Text == "{}", "no stale asynchronous JSON");
        await Click("codec");
        const string text = "中文 + 100%\n第二行";
        foreach (var pair in new[] { ("Base64","Decode64"), ("Url","Unescape") })
        {
            Box("input").Text = text;
            await Click(pair.Item1);
            await Wait("encode", () => Get<Button>("reuse").IsEnabled);
            if (pair.Item1 == "Url") capture("encoding" + suffix, win);
            await Click("reuse");
            Require(AutomationProperties.GetHelpText(Get<Button>(pair.Item2)) == "Ctrl+Enter", "inverse " + pair.Item1);
            await Click(pair.Item2);
            await Wait("decode", () => Box("output").Text == text);
            await Click("undo");
            Require(Box("input").Text == text && Box("output").Text == "", "restore " + pair.Item1);
            Require(AutomationProperties.GetHelpText(Get<Button>(pair.Item1)) == "Ctrl+Enter", "original action");
            await Click(pair.Item1);
            await Wait("encode again", () => Get<Button>("reuse").IsEnabled);
            await Click("reuse");
            var replaced = Box("input").Text;
            Box("input").Text = "new draft";
            Require(!Get<Button>("undo").IsEnabled, "no stale restore after editing");
            Box("input").Text = replaced;
            Require(!Get<Button>("undo").IsEnabled, "typing the same text cannot restore undo");
        }
        await Wait("checksum available", () => Get<Button>("checkfile").IsVisible);
        await Click("checkfile");
        await Wait("checksum algorithms", () => Get<Button>("pick").IsEnabled);
        string path = Path.Combine(db.DirectoryPath, "sample.txt");
        File.WriteAllText(path, "abc");
        await Click("pick");
        await Wait("SHA256", () => Box("digest").Text?.Length == 64);
        var digest = Box("digest").Text!;
        Box("list").Text = new string('0',64) + "  another.txt\n" + digest + " *sample.txt";
        await Wait("checks expected file", () => Get<TextBlock>("check").Text == T("摘要一致", "Matches"));
        Require(Get<TextBlock>("check").Text == T("摘要一致", "Matches"), "checks expected file");
        await Task.Delay(250);
        capture("checksum" + suffix, win);
        Box("list").Text += "\n" + new string('0',64) + "  other/sample.txt";
        await Wait("duplicate filename rejected", () => Get<TextBlock>("check").Text == T("清单中有多个同名文件。","Multiple entries have this name."));
        Require(Get<TextBlock>("check").Text == T("清单中有多个同名文件。","Multiple entries have this name."), "duplicate filename rejected");
        using (var large = File.Create(path)) large.SetLength(128L * 1024 * 1024);
        Get<Button>("retry").RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
        Get<Button>("cancel").RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
        await Task.Delay(150);
        Require(Box("digest").Text == "" && !Get<Button>("copy").IsEnabled, "cancel leaves no result");
        Get<Button>("retry").RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
        Get<Button>("json").RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
        await Task.Delay(200);
        Require(Box("input").Text == "{}" && Box("output").Text == "", "rapid switch fences checksum");
        await Click("checkfile");
        Require(Box("digest").Text == "" && !Get<Button>("cancel").IsVisible, "cancelled job stays cancelled");
        File.WriteAllText(path, "abc");
        await Click("retry");
        await Wait("retry hash", () => Box("digest").Text == digest);
        Get<ComboBox>("source").SelectedIndex = 1;
        Require(Box("digest").Text == "" && Box("list").Text is null or "", "separate checksum input");
        Box("verifyText").Text = "abc";
        Get<ComboBox>("algorithm").SelectedIndex = 4;
        await Click("hashText");
        await Wait("CRC32", () => Box("digest").Text == "352441c2");
        Box("verifyText").Text += " ";
        Require(Box("digest").Text == "" && !Get<Button>("copy").IsEnabled, "edited checksum invalidated");
        Get<ComboBox>("source").SelectedIndex = 0;
        Require(Get<ComboBox>("algorithm").SelectedIndex == 0 && Get<Button>("retry").IsVisible, "file controls restored");
        await Click("qr");
        var qrText = Box("qr-input");
        var correction = Get<ComboBox>("level");
        var scale = Get<ComboBox>("scale");
        Require(correction.SelectedIndex == 1 && scale.SelectedIndex == 2 && !Get<Button>("save").IsEnabled,
            "QR defaults M and 8x without empty save");
        qrText.Text = text;
        await Click("generate");
        await Wait("QR generated", () => Get<Button>("save").IsEnabled);
        await Task.Delay(250);
        capture("qr" + suffix, win);
        await Click("save");
        string saved = Path.Combine(db.DirectoryPath, "code.png");
        await Wait("PNG saved", () => File.Exists(saved) && Get<Button>("save").IsEnabled);
        Require(File.ReadAllBytes(saved).SequenceEqual(ToolboxQr.Generate(text, 1, 8, default)), "PNG saved from preview");
        File.Copy(saved, Path.Combine(Environment.GetEnvironmentVariable("FLOE_TEST_IMAGES")!, "saved" + suffix + ".png"), true);
        qrText.Text = "new";
        Require(!Get<Button>("save").IsEnabled && Get<Image>("preview").Source == null, "QR edit invalidates image immediately");
        await Click("generate");
        await Wait("QR changed", () => Get<Button>("save").IsEnabled);
        correction.SelectedIndex = 3;
        Require(!Get<Button>("save").IsEnabled, "QR correction invalidates save");
        await Click("generate");
        await Wait("QR high", () => Get<Button>("save").IsEnabled);
        scale.SelectedIndex = 0;
        Require(!Get<Button>("save").IsEnabled, "QR scale invalidates save");
        qrText.Text = new string('中', 120);
        await Click("generate");
        await Task.Delay(180);
        Require(!Get<Button>("save").IsEnabled && Get<Image>("preview").Source == null, "QR too long has no stale image");
        qrText.Text = "abc";
        Get<Button>("generate").RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
        win.Close();
        await Wait("toolbox closed", () => toolboxWindow == null);
        Require(input.Text == "Keep this draft" && app.Active == null && db.Threads().Count == 0, "main draft preserved, no task");
        File.WriteAllLines(Path.Combine(db.DirectoryPath, "toolbox-passed"), log);
    }
}
