// SPDX-License-Identifier: MPL-2.0
#if DEBUG
using Avalonia.Input;
using Avalonia.LogicalTree;
using System.Net;
using System.Security.Cryptography;

namespace Floe.Windows;

internal sealed partial class Store
{
    internal void MarkSyntheticKey(string id)
    {
        if (!Program.Smoke || HasKey(id)) throw new InvalidOperationException();
        Set("key/" + id, "opaque-fixture");
    }
}

internal sealed partial class Workbench
{
    private HttpMessageHandler? discoveryFixture;
    private sealed class DiscoveryStub : HttpMessageHandler
    {
        internal int Requests;
        internal bool Bearer, ApiKey;
        internal Uri? Target;
        internal HttpStatusCode Status = HttpStatusCode.OK;
        internal TaskCompletionSource? Hold;
        internal string Payload = """{"data":[{"id":"studio-2"},{"id":"studio-1"},{"id":"studio-2"},{"id":"bad\nrow"},{"id":""},{"id":"studio/embedding-v1"},{"id":"RERANKER-v3"},{"id":4}]}""";
        protected override async Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken token)
        {
            Requests++;
            Target = request.RequestUri;
            ApiKey = request.Headers.Contains("x-api-key") && request.Headers.Contains("anthropic-version");
            Bearer = request.Headers.Authorization?.Scheme == "Bearer";
            if (Hold != null) await Hold.Task; // Simulate a server which finishes after cancellation.
            return new HttpResponseMessage(Status) { Content = new StringContent(Payload) };
        }
    }

    private async Task CheckProviderChoices(Action<string, Window?> capture)
    {
        if (!Program.Smoke || ShowActivated || app.Active != null || app.Link != null || prefs.Models.Count != 0)
            throw new InvalidOperationException("Expected isolated first launch");
        using var stub = new DiscoveryStub();
        discoveryFixture = stub;
        var lang = Environment.GetEnvironmentVariable("FLOE_TEST_PROVIDER_CHOICES");
        prefs.Chinese = lang == "zh";
        prefs.Theme = prefs.Chinese ? "Light" : "Dark";
        prefs.Notifications = false;
        Program.ApplyTheme(prefs);
        LayoutApp();
        void Check(bool ok, string label)
        {
            if (!ok) throw new InvalidDataException(label);
            File.AppendAllText(Path.Combine(db.DirectoryPath, "choices.log"), "PASS " + lang + " " + label + "\n");
        }
        async Task Wait(string label, Func<bool> ready)
        {
            for (int i = 0; !ready(); i++)
            {
                if (i > 140) throw new TimeoutException(label);
                await Task.Delay(25);
            }
            await Task.Delay(160);
        }
        using var catalog = typeof(Workbench).Assembly.GetManifestResourceStream("Floe.ProviderCatalog.json")!;
        Check(Convert.ToHexStringLower(SHA256.HashData(catalog)) == Environment.GetEnvironmentVariable("FLOE_TEST_CATALOG"),
            "embedded catalog matches common snapshot");
        Check(ReadProviders(null).Length == 0 && ReadProviders(new MemoryStream("{"u8.ToArray())).Length == 0 &&
            ReadProviders(new MemoryStream("""{"schemaVersion":2}"""u8.ToArray())).Length == 0, "manual fallback");
        input.Text = "unsent task";
        input.SelectionStart = 0;
        input.SelectionEnd = 6;
        await Task.Delay(240);
        async Task<Window> Open()
        {
            await PressDesktopButton((Button)SettingsGear());
            await Wait("settings", () => OwnedWindows.Count == 1);
            var dialog = OwnedWindows.Single();
            dialog.Width = prefs.Chinese ? 850 : 570;
            dialog.Height = prefs.Chinese ? 670 : 430;
            await Task.Delay(250);
            await PressDesktopButton((Button)SettingsTarget(dialog,"page.1")!);
            await Wait("model list", () => SettingsTarget(dialog, "addModel") != null);
            Check(!dialog.ShowActivated && dialog.Bounds.Width == (prefs.Chinese ? 850 : 570), "ordinary settings window");
            return dialog;
        }
        Control SettingsGear() => this.GetLogicalDescendants().OfType<Button>().Single(b =>
            Avalonia.Automation.AutomationProperties.GetAutomationId(b) == "sidebar.settings");
        var w = await Open();
        TControl Id<TControl>(string id) where TControl : Control =>
            SettingsTarget(w, id) as TControl ?? throw new InvalidDataException("Missing " + id);
        Button SaveButton() => w.GetLogicalDescendants().OfType<Button>().Single(b => b.Content as string == T("保存","Save"));
        async Task Click(string id)
        {
            await PressDesktopButton(Id<Button>(id));
            await Task.Delay(180);
        }
        async Task EditStudio()
        {
            await PressDesktopButton(w.GetLogicalDescendants().OfType<Button>().Single(b =>
                Avalonia.Automation.AutomationProperties.GetName(b)?.StartsWith("Studio  ·  ", StringComparison.Ordinal) == true));
            await Wait("profile editor", () => Field("modelName").IsEffectivelyVisible);
        }
        await Click("addModel");
        ComboBox Preset() => Id<ComboBox>("preset");
        ComboBox Choices() => Id<ComboBox>("suggestions");
        TextBox Field(string id) => Id<TextBox>(id);
        void SelectPreset(string title) => Preset().SelectedIndex = Preset().Items.Cast<string>().ToList().IndexOf(title);
        bool Listed(string id) => Choices().Items.Cast<string>().Any(x => x.EndsWith(" · " + id, StringComparison.Ordinal));
        Check(Preset().ItemCount == ProviderChoices.Value.Length + 1 &&
            ProviderChoices.Value.All(p => p.Name is not "Google Gemini Images" and not "Azure OpenAI") &&
            Preset().SelectedIndex == 0, "compatible providers and custom endpoint");
        Check(ProviderChoices.Value.Sum(x => x.Models.Length) > 0,
            $"catalog projection {ProviderChoices.Value.Length} providers, {ProviderChoices.Value.Sum(x => x.Models.Length)} model entries");
        SelectPreset("OpenAI");
        Check(Id<ComboBox>("protocol").SelectedIndex == 1 && Choices().ItemCount > 0, "responses template");
        Check(!Listed("text-embedding-3-small") && !Listed("gpt-image-1.5") &&
            !ProviderChoices.Value.Any(x => x.Models.Any(m => m is "mistral-embed" or "voxtral-mini-latest" or "qwen3-omni-flash")) &&
            !ModelOption("vendor/bge-reranker-v2", "") && ModelOption("vendor/vision-chat", ""),
            "exclude non-conversation suggestions without excluding vision chat");
        var legacy = Environment.GetEnvironmentVariable("FLOE_TEST_UNLISTED");
        if (!string.IsNullOrEmpty(legacy))
            Check(!Listed(legacy), "retired fixture absent from official suggestions");
        SelectPreset("DeepSeek");
        Check(Field("endpoint").Text == "https://api.deepseek.com" && Id<ComboBox>("protocol").SelectedIndex == 0 &&
            Choices().ItemCount > 0 && stub.Requests == 0 && string.IsNullOrEmpty(Field("modelID").Text), "chat template, no implicit model or request");
        await Task.Delay(200);
        capture(lang + "-preset", w);
        Choices().BringIntoView();
        await Task.Delay(180);
        Choices().SelectedIndex = 0;
        var chosen = Field("modelID").Text;
        Check(!string.IsNullOrEmpty(chosen) && Listed(chosen), "catalog choice fills editable ID");
        Field("modelName").Text = "Studio";
        Field("key").Text = Guid.NewGuid().ToString("N");
        await Click("probe");
        Check(stub.Requests == 1 && stub.Bearer && !stub.ApiKey && stub.Target?.AbsoluteUri == "https://api.deepseek.com/models" &&
            Field("modelID").Text == chosen && Listed("studio-2") && Listed(chosen!) &&
            Choices().ItemCount == ProviderChoices.Value.Single(x => x.Name == "DeepSeek").Models.Length + 2,
            "server results deduplicated alongside catalog, current ID retained");
        Field("modelID").Text = "";
        SelectPreset("Anthropic");
        Check(!Listed("studio-1") && string.IsNullOrEmpty(Field("key").Text) && Field("modelName").Text == "Studio" &&
            Id<Button>("probe").Content as string == T("获取模型","Fetch models"), "source change clears typed key and old list");
        Field("key").Text = Guid.NewGuid().ToString("N");
        await Click("probe");
        Check(stub.ApiKey && !stub.Bearer && stub.Target?.AbsoluteUri == "https://api.anthropic.com/v1/models" &&
            Listed("studio-1"), "Anthropic discovery without ID");
        Choices().SelectedIndex = 1;
        Check(Field("modelID").Text == "studio-1", "service model selection");
        Field("endpoint").Text = "http://127.0.0.1:19876/v1";
        Check(Preset().SelectedIndex == 0 && !Choices().IsEffectivelyVisible && string.IsNullOrEmpty(Field("key").Text),
            "custom localhost does not inherit temporary key or list");
        Id<ComboBox>("protocol").SelectedIndex = 0;
        Field("modelID").Text = "";
        await Click("probe");
        Check(Choices().ItemCount == 2 && !stub.Bearer && !stub.ApiKey &&
            stub.Target?.AbsolutePath == "/v1/models" && prefs.Models.Count == 0, "custom service, no real network or save");
        capture(lang + "-service", w);
        stub.Hold = new();
        await Click("probe");
        Check(Id<Button>("probe").Content as string == T("取消测试","Cancel test"), "explicit cancel action");
        Field("endpoint").Text = "https://private.invalid/custom";
        stub.Hold.SetResult();
        stub.Hold = null;
        await Task.Delay(250);
        Check(!Choices().IsEffectivelyVisible && string.IsNullOrEmpty(Field("modelID").Text), "late list ignored");
        Field("modelID").Text = "manual-embed-id";
        foreach (var status in new[] { HttpStatusCode.Unauthorized, HttpStatusCode.Redirect, HttpStatusCode.NotFound })
        {
            stub.Status = status;
            int before = stub.Requests;
            await Click("probe");
            Check(stub.Requests == before + 1 && Field("modelID").Text == "manual-embed-id" && !Choices().IsEffectivelyVisible,
                "manual ID preserved on HTTP " + (int)status);
        }
        stub.Status = HttpStatusCode.OK;
        foreach (var payload in new[] { "{", """{"data":[]}""", new string(' ', 2097153) })
        {
            stub.Payload = payload;
            await Click("probe");
            Check(Field("modelID").Text == "manual-embed-id" && !Choices().IsEffectivelyVisible, "manual ID preserved on invalid, empty or large list");
        }
        var manuallyEntered = string.IsNullOrEmpty(legacy) ? "manual-embed-id" : legacy;
        Field("modelID").Text = manuallyEntered;
        await PressDesktopButton(SaveButton());
        await Wait("save custom model", () => prefs.Models.Count == 1);
        var original = prefs.Models.Single();
        Check(original.Model == manuallyEntered && original.Name == "Studio" && original.Provider == "chat" &&
            original.BaseUrl == "https://private.invalid/custom" && db.Load().Current() == original, "manual profile saved as default");
        db.MarkSyntheticKey(original.Id);
        await EditStudio();
        Check(Field("modelID").Text == manuallyEntered && Field("endpoint").Text == original.BaseUrl &&
            Preset().SelectedIndex == 0, "custom ID and address survive reopening");
        SelectPreset("OpenAI");
        Check(Field("modelID").Text == manuallyEntered, "template selection never overwrites a user ID");
        // The catalog row appeared above the test button. Complete that layout
        // before scrolling the button into view for the normal pointer hit test.
        await Wait("template layout", () => Choices().IsEffectivelyVisible && Choices().Bounds.Height > 0);
        int count = stub.Requests;
        await Click("probe");
        await PressDesktopButton(SaveButton());
        await Task.Delay(200);
        Check(stub.Requests == count && db.Load().Current() == original && db.HasKey(original.Id) &&
            Id<ToggleSwitch>("clearKey").IsEffectivelyVisible, "saved credential cannot follow changed address");
        Id<ToggleSwitch>("clearKey").IsChecked = true;
        Choices().SelectedIndex = 0;
        string updated = Field("modelID").Text!;
        await PressDesktopButton(SaveButton());
        await Wait("update", () => !db.HasKey(original.Id));
        Check(db.Load().Current() == (original with { BaseUrl = "https://api.openai.com/v1", Provider = "responses", Model = updated }),
            "explicit removal, original UUID, name, default and capabilities");
        w.Close();
        await Wait("back", () => OwnedWindows.Count == 0);
        Check(input.Text == "unsent task" && input.SelectedText == "unsent" && app.Active == null, "draft and selection after save");
        w = await Open();
        await EditStudio();
        Check(Preset().SelectedItem as string == "OpenAI" && Field("modelID").Text == updated && Listed(updated) &&
            stub.Requests == count, "reopen identifies preset without network");
        capture(lang + "-reopened", w);
        Field("modelID").Text = "discard-this";
        w.RaiseEvent(new KeyEventArgs { RoutedEvent = KeyDownEvent, Key = Key.Escape });
        await Wait("cancel", () => Id<Button>("addModel").IsEffectivelyVisible);
        Check(db.Load().Current()?.Model == updated && stub.Requests == count, "Escape preserves saved model");
        w.Close();
        await Wait("done", () => OwnedWindows.Count == 0);
    }
}
#endif
