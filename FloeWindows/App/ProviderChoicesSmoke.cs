// SPDX-License-Identifier: MPL-2.0
#if DEBUG
using Avalonia.Input;
using Avalonia.LogicalTree;
using System.Net;
using System.Text.Json;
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
    private sealed class DiscoveryStub : DelegatingHandler
    {
        internal DiscoveryStub() : base(new HttpClientHandler { UseProxy=false, UseCookies=false, AllowAutoRedirect=false }) { }
        internal required Uri Loopback;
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
            if (Target == Loopback)
            {
                if (request.Method != HttpMethod.Get || request.Headers.Authorization != null ||
                    request.Headers.Contains("x-api-key")) throw new InvalidOperationException();
                return await base.SendAsync(request,token);
            }
            if (Hold != null) await Hold.Task; // Simulate a server which finishes after cancellation.
            return new HttpResponseMessage(Status) { Content = new StringContent(Payload) };
        }
    }

    private async Task CheckProviderChoices(Action<string, Window?> capture)
    {
        if (!Program.Smoke || ShowActivated || app.Active != null || app.Link != null || prefs.Models.Count != 0)
            throw new InvalidOperationException("Expected isolated first launch");
        if (!int.TryParse(Environment.GetEnvironmentVariable("FLOE_TEST_MODELS_PORT"),out var port) || port is <1 or >65535)
            throw new InvalidOperationException("Expected loopback fixture");
        var service = $"http://127.0.0.1:{port}/v1";
        using var stub = new DiscoveryStub { Loopback=new Uri(service+"/models") };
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
        object Entry(string id, string url="https://example.invalid", string auth="bearer") => new {
            availability="available", presetID=id, name="Fixture "+id, defaultProtocol="openai-chat-completions",
            authStyle=auth, baseURL=url, aliases=new object[] { false, "示例", "Example" }, models=new[] { "alpha" }
        };
        var sample = new object[] { Entry("first"), new { availability="available" }, Entry("bad","!"),
            Entry("unsafe","http://not-local.invalid"), Entry("unsupported",auth:"oauth"),
            Entry("FIRST"), 9, Entry("last") };
        var valid = ReadProviders(new MemoryStream(JsonSerializer.SerializeToUtf8Bytes(new { schemaVersion=1, providers=sample })));
        Check(valid.Select(x=>x.Id).SequenceEqual(new[]{"first","last"}) && valid.All(x=>x.Terms.Contains("示例")),
            "bad endpoint, unsupported auth, broken rows and duplicate ID do not evict good templates");
        bool Excluded(object outputs) => OnlyNonTextOutput(JsonSerializer.SerializeToElement(new {
            architecture=new { output_modalities=outputs }
        }));
        Check(Excluded(new[]{" AUDIO ", "speech", "transcription", "image", "video", "embeddings", "rerank", "decisions"}) &&
            Excluded(Enumerable.Repeat("audio",16)) && !Excluded(Enumerable.Repeat("audio",17)) &&
            Excluded(new[]{new string(' ',27)+"audio"}) && !Excluded(new[]{new string(' ',28)+"audio"}),
            "non-text declarations respect count and UTF8 byte limits");
        Check(!Excluded(Array.Empty<string>()) && !Excluded("audio") && !Excluded(new[]{"audio","text"}) &&
            !Excluded(new[]{"audio","unknown"}) && !Excluded(new object[]{"video",false}),
            "empty, malformed, mixed and unknown declarations retained");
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
        ListBox Choices() => Id<ListBox>("suggestions");
        TextBox Field(string id) => Id<TextBox>(id);
        void SelectPreset(string title) => Preset().SelectedIndex = Preset().Items.Cast<string>().ToList().IndexOf(title);
        bool Listed(string id) => Choices().Items.Cast<string>().Any(x => x.EndsWith(" · " + id, StringComparison.Ordinal));
        Check(Preset().ItemCount == ProviderChoices.Value.Length + 1 &&
            ProviderChoices.Value.All(p => p.Name is not "Google Gemini Images" and not "Azure OpenAI") &&
            Preset().SelectedIndex == 0, "compatible providers and custom endpoint");
        Check(ProviderChoices.Value.Sum(x => x.Models.Length) > 0,
            $"catalog projection {ProviderChoices.Value.Length} providers, {ProviderChoices.Value.Sum(x => x.Models.Length)} model entries");
        bool expanded = Environment.GetEnvironmentVariable("FLOE_TEST_CATALOG_118")=="1";
        if (expanded)
        {
            var additions = new (string Id, string Query, string Address)[] {
                ("moonshot-cn","Kimi 国内","https://api.moonshot.cn/v1"),
                ("minimax-cn","稀宇科技中国","https://api.minimax.cn/v1"),
                ("zai","GLM Global","https://api.z.ai/api/paas/v4"),
                ("alibaba-sg","百炼新加坡","https://dashscope-intl.aliyuncs.com/compatible-mode/v1"),
                ("siliconflow-intl","硅基国际","https://api.siliconflow.com/v1"),
                ("tencent-tokenhub","腾讯混元","https://tokenhub.tencentmaas.com/v1"),
                ("baidu-qianfan","百度智能云","https://qianfan.baidubce.com/v2"),
                ("nvidia-nim","英伟达 NIM","https://integrate.api.nvidia.com/v1"),
                ("deepinfra","Deep Infra","https://api.deepinfra.com/v1/openai")
            };
            foreach (var entry in additions)
            {
                await Click("providerSearch");
                Field("providerQuery").Text=new Uri(entry.Address).Host.ToUpperInvariant();
                Check(Id<StackPanel>("providerResults").Children.OfType<Button>().FirstOrDefault()==Id<Button>("providerResult."+entry.Id),
                    "exact domain before inherited aliases "+entry.Id);
                Field("providerQuery").Text=entry.Address+"/";
                Check(Id<StackPanel>("providerResults").Children.OfType<Button>().Single()==Id<Button>("providerResult."+entry.Id),
                    "full HTTPS address resolves only to the matching template "+entry.Id);
                Field("providerQuery").Text=entry.Query;
                var row=Id<Button>("providerResult."+entry.Id);
                await Wait(entry.Id,()=>row.IsEffectivelyVisible && row.Bounds.Height>0);
                if (entry.Id=="moonshot-cn") capture(lang+"-regional",w);
                await Click("providerResult."+entry.Id);
                Check(Field("endpoint").Text==entry.Address && Id<ComboBox>("protocol").SelectedIndex==0 &&
                    Choices().ItemCount>0 && string.IsNullOrEmpty(Field("modelID").Text) && stub.Requests==0,
                    "alias selects explicit chat endpoint without fetching or filling ID "+entry.Id);
            }
        }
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
        var oldKey=Field("key").Text;
        await Click("providerSearch");
        var query=Field("providerQuery");
        bool Result(string id) => SettingsTarget(w,"providerResult."+id) is Button;
        query.Text="HTTPS://API.OPENAI.COM:443/v1/";
        Check(Result("openai") && Id<StackPanel>("providerResults").Children.OfType<Button>().Count()==1,
            "full endpoint accepts host case, default TLS port and trailing slash");
        foreach (var invalid in new[]{"http://api.openai.com/v1", "https://api.openai.com/other",
            "https://api.openai.com/V1", "https://api.openai.com/x/../v1", "https://api.openai.com/v1?",
            "https://api.openai.com/v1#x", "https://id@api.openai.com/v1", "https://api.openai.com:444/v1"})
        {
            query.Text=invalid;
            Check(!Id<StackPanel>("providerResults").Children.OfType<Button>().Any(),"other endpoint not suggested");
        }
        query.Text="dEePsEeK";
        Check(Result("deepseek") && !Result("anthropic"),"case-insensitive provider name");
        query.Text="google-gemini-chat";
        Check(Result("google-gemini-chat") && !Result("google"),"stable preset ID");
        query.Text="克劳德";
        var oldResult=Id<Button>("providerResult.anthropic");
        query.Text="自定义";
        Check(Result("custom"),"custom remains searchable");
        query.Text="no results xyz";
        oldResult.RaiseEvent(new Avalonia.Interactivity.RoutedEventArgs(Button.ClickEvent));
        Check(!Id<StackPanel>("providerResults").Children.OfType<Button>().Any() &&
            Preset().SelectedItem as string=="DeepSeek" && Field("key").Text==oldKey && Field("modelID").Text==chosen &&
            Listed("studio-2") && stub.Requests==1, "no match or stale click cannot change account, model, discovery or credential");
        query.Text="深度求索";
        await Wait("active alias",()=>Result("deepseek") && Id<Button>("providerResult.deepseek").Bounds.Height>0);
        query.BringIntoView();
        await Task.Delay(200);
        capture(lang+"-provider-search",w);
        query.RaiseEvent(new KeyEventArgs { RoutedEvent=KeyDownEvent, Key=Key.Down });
        var selectedResult=Id<Button>("providerResult.deepseek");
        Check(selectedResult.IsFocused && Preset().SelectedItem as string=="DeepSeek","Down navigates without applying");
        selectedResult.RaiseEvent(new KeyEventArgs { RoutedEvent=KeyDownEvent, Key=Key.Up });
        Check(query.IsFocused,"Up returns to provider query");
        query.RaiseEvent(new KeyEventArgs { RoutedEvent=KeyDownEvent, Key=Key.Escape });
        Check(!query.IsEffectivelyVisible && Preset().IsEffectivelyVisible && Preset().SelectedItem as string=="DeepSeek" &&
            Field("key").Text==oldKey && Field("modelID").Text==chosen && Listed("studio-2") && stub.Requests==1,
            "Escape dismisses search without discarding unsaved edits");
        var originalPayload=stub.Payload;
        stub.Payload=JsonSerializer.Serialize(new { data=new[]{new { id=chosen, architecture=new {output_modalities=new[]{"audio"}} }} });
        await Click("probe");
        Check(!Listed(chosen!) && Field("modelID").Text==chosen &&
            Id<TextBlock>("providerStatus").Text==T("连接成功，列表中有该模型。","Connected. Model found in the list."),
            "raw model found, catalog cannot reintroduce a service-declared non-chat recommendation");
        stub.Payload="""{"data":[]}""";
        await Click("probe");
        Check(Listed(chosen!),"new empty response removes stale exclusion");
        stub.Payload=originalPayload;
        Field("modelID").Text = "";
        await Click("providerSearch");
        query.Text="cLaUdE";
        await Wait("English alias",()=>Result("anthropic") && Id<Button>("providerResult.anthropic").Bounds.Height>0);
        await Click("providerResult.anthropic");
        Check(!query.IsEffectivelyVisible && Preset().SelectedItem as string=="Anthropic","alias selection uses the normal template change");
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
        Field("endpoint").Text=service;
        Field("modelID").Text="voice-unfamiliar";
        await Click("probe");
        await Wait("loopback list",()=>Listed("mixed"));
        Check(stub.Target==stub.Loopback && !Listed("voice-unfamiliar") && !Listed("only-pixels") &&
            Choices().ItemCount==6 && new[]{"mixed","unknown","empty","malformed","duplicate","legacy"}.All(Listed) &&
            Field("modelID").Text=="voice-unfamiliar" &&
            Id<TextBlock>("providerStatus").Text==T("连接成功，列表中有该模型。","Connected. Model found in the list."),
            "loopback list filters only clear non-text outputs, preserves original match and manual ID");
        Field("endpoint").Text="http://127.0.0.1:19876/v1";
        Field("modelID").Text="";
        stub.Hold = new();
        await Click("probe");
        Check(Id<Button>("probe").Content as string == T("取消测试","Cancel test"), "explicit cancel action");
        Field("endpoint").Text = "https://private.invalid/custom";
        stub.Hold.SetResult();
        stub.Hold = null;
        await Task.Delay(250);
        Check(!Choices().IsEffectivelyVisible && string.IsNullOrEmpty(Field("modelID").Text), "late list ignored");
        Field("modelID").Text = "manual-embed-id";
        int discoveryCount = stub.Requests;
        stub.Status = HttpStatusCode.MethodNotAllowed;
        await Click("probe");
        Check(stub.Requests == discoveryCount + 1 && stub.Target?.AbsolutePath == "/custom/models" &&
            Field("modelID").Text == "manual-embed-id", "list failure never invokes the model");
        stub.Status = HttpStatusCode.OK;
        stub.Payload = "data: {\"choices\":[{\"delta\":{\"content\":\"OK\"},\"finish_reason\":\"stop\"}]}\n\n";
        await Click("testModel");
        await Wait("model response", () => Id<TextBlock>("providerStatus").Text ==
            T("模型已返回文字。", "The model returned text."));
        Check(stub.Requests == discoveryCount + 2 && stub.Target?.AbsolutePath == "/custom/chat/completions" &&
            !stub.Bearer && !stub.ApiKey && prefs.Models.Count == 0, "explicit text probe without saving");
        stub.Hold = new();
        await Click("testModel");
        Field("modelID").Text = "manual-embed-id-2";
        stub.Hold.SetResult();
        stub.Hold = null;
        await Task.Delay(250);
        Check(!Id<TextBlock>("providerStatus").IsVisible, "late model response ignored after edit");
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
        foreach (var payload in new[] { "{", """{"data":[]}""", new string(' ', 4194305) })
        {
            stub.Payload = payload;
            await Click("probe");
            Check(Field("modelID").Text == "manual-embed-id" && !Choices().IsEffectivelyVisible, "manual ID preserved on invalid, empty or large list");
        }
        var manuallyEntered = string.IsNullOrEmpty(legacy) ? "manual-embed-id" : legacy;
        Field("modelID").Text = manuallyEntered;
        Field("contextTokens").Text = "32000";
        Field("maxOutputTokens").Text = "32768";
        await PressDesktopButton(SaveButton());
        await Task.Delay(150);
        Check(prefs.Models.Count == 0 && db.Load().Models.Count == 0, "oversized output rejected before save");
        Field("maxOutputTokens").Text = "8192";
        Id<ComboBox>("reasoningEffort").SelectedIndex = 3;
        Id<ToggleSwitch>("omitReasoning").IsChecked = true;
        Check(!Id<ComboBox>("reasoningEffort").IsEnabled,"omission disables effort");
        Field("maxOutputTokens").BringIntoView();
        await Task.Delay(350);
        capture(lang+"-parameters",w);
        await PressDesktopButton(SaveButton());
        await Wait("save custom model", () => prefs.Models.Count == 1);
        var original = prefs.Models.Single();
        Check(original.Model == manuallyEntered && original.Name == "Studio" && original.Provider == "chat" &&
            original.BaseUrl == "https://private.invalid/custom" && db.Load().Current() == original, "manual profile saved as default");
        db.MarkSyntheticKey(original.Id);
        await EditStudio();
        Check(Field("modelID").Text == manuallyEntered && Field("endpoint").Text == original.BaseUrl &&
            Preset().SelectedIndex == 0, "custom ID and address survive reopening");
        Check(original is { ContextTokens:32000, MaxOutputTokens:8192, OmitReasoningParameters:true } &&
            Field("contextTokens").Text=="32000" && Field("maxOutputTokens").Text=="8192" &&
            Id<ComboBox>("reasoningEffort").SelectedIndex==3 && !Id<ComboBox>("reasoningEffort").IsEnabled &&
            db.EffortLevel(null,"plan",EffortBinding.ModelKey(original))=="high","model limits and reasoning reopen");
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
        if (expanded)
        {
            var saved=prefs.Models.Single();
            var prior=saved with { BaseUrl="https://api.together.xyz/v1", Provider="chat", Model="existing-custom" };
            db.CommitModel(prefs,saved,prior,true);
            db.MarkSyntheticKey(prior.Id);
            w=await Open();
            await EditStudio();
            await Click("providerSearch");
            Field("providerQuery").Text="api.together.xyz";
            var together=Id<Button>("providerResult.together");
            await Wait("prior domain",()=>together.Bounds.Height>0);
            Check(Preset().SelectedIndex==0 && Field("endpoint").Text==prior.BaseUrl &&
                Field("modelID").Text==prior.Model && stub.Requests==count,"old domain is searchable without migrating the existing account");
            capture(lang+"-prior-domain",w);
            await Click("providerResult.together");
            Check(Field("endpoint").Text=="https://api.together.ai/v1" && Field("modelID").Text==prior.Model,
                "explicit selection targets new Together endpoint while retaining manual ID");
            await Click("probe");
            await PressDesktopButton(SaveButton());
            await Task.Delay(200);
            Check(db.Load().Current()==prior && stub.Requests==count && db.HasKey(prior.Id),
                "saved credential cannot migrate between Together domains");
            w.Close();
            await Wait("prior profile",()=>OwnedWindows.Count==0);
            db.CommitModel(prefs,prior,saved,true,"");
        }
        w=await Open();
        await Click("addModel");
        Field("endpoint").Text="https://fixture.invalid/v1";
        stub.Payload=originalPayload;
        await Click("probe");
        Choices().SelectedIndex=0;
        Field("modelSearch").Text="STUDIO-1";
        Check(Choices().ItemCount==1 && Listed("studio-1"),"filter online models");
        Choices().Selection.Select(0);
        Field("modelSearch").Text="";
        Check(Choices().SelectedItems!.Count==2 && Field("modelID").Text=="studio-2",$"selection survives filtering {Choices().Selection.Count} {Field("modelID").Text}");
        stub.Status=HttpStatusCode.ServiceUnavailable;
        await Click("probe");
        Check(Choices().SelectedItems!.Count==2 && Listed("studio-1"),"failed refresh keeps choices");
        stub.Status=HttpStatusCode.OK;
        stub.Payload="""{"models":["studio-1","studio-2"]}""";
        await Click("probe");
        Check(Choices().Items[0]?.ToString()?.EndsWith("studio-1")==true,"successful retry replaces stale results");
        await Wait("retry",()=>Choices().SelectedItems!.Count==2);
        capture(lang+"-multi",w);
        Field("contextTokens").Text="65536";
        Field("maxOutputTokens").Text="4096";
        Id<ComboBox>("reasoningEffort").SelectedIndex=2;
        await PressDesktopButton(SaveButton());
        await Wait("batch save",()=>prefs.Models.Count==3);
        Check(db.Load().Models.Skip(1).Select(x=>x.Model).SequenceEqual(new[]{"studio-2","studio-1"}) &&
            db.Load().Current()?.Model==updated,"one save adds both models without changing default");
        Check(db.Load().Models.Skip(1).All(x=>x is { ContextTokens:65536, MaxOutputTokens:4096, OmitReasoningParameters:false }
            && db.EffortLevel(null,"agent",EffortBinding.ModelKey(x))=="medium"),"batch limits and model effort");
        await EditStudio();
        Field("maxOutputTokens").Text="";
        Id<ToggleSwitch>("omitReasoning").IsChecked=false;
        Id<ComboBox>("reasoningEffort").SelectedIndex=0;
        await PressDesktopButton(SaveButton());
        await Wait("clear model limits",()=>db.Load().Current()?.MaxOutputTokens==0);
        Check(db.Load().Models[1].MaxOutputTokens==4096 && db.EffortLevel(null,"agent",EffortBinding.ModelKey(db.Load().Current()!))==null,
            "restoring automatic does not modify the other models");
        w.Close();
        await Wait("batch done",()=>OwnedWindows.Count==0);
        w = await Open();
        await EditStudio();
        Id<ToggleSwitch>("hideModel").IsChecked=true;
        await PressDesktopButton(SaveButton());
        await Wait("hidden",()=>prefs.Current()==null);
        var hidden = db.Load().Models.Single(x=>x.Id==original.Id);
        Check(hidden.Enabled && !hidden.Primary && db.Load().Selected==null,"hiding the default never reroutes requests");
        prefs.ApprovalModel=hidden.Id;
        db.Save(prefs);
        await EditStudio();
        Id<ToggleSwitch>("modelEnabled").IsChecked=false;
        await PressDesktopButton(SaveButton());
        await Wait("disabled",()=>prefs.ApprovalModel==null);
        Check(!db.Load().Models.Single(x=>x.Id==original.Id).Enabled && db.Load().ApprovalModel==null,
            "disabled reviewer unassigned");
        w.Close();
        await Wait("visibility done",()=>OwnedWindows.Count==0);
    }
}
#endif
