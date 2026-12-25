// SPDX-License-Identifier: MPL-2.0
#if DEBUG
using Avalonia.Automation;
using Avalonia.Input;
using Avalonia.Interactivity;
using Avalonia.LogicalTree;
using Floe.Windows.Extensions;
using System.Text.Json.Nodes;

namespace Floe.Windows;

internal sealed partial class Workbench
{
    private string? skillFixture;
    private sealed record OfflineExample(string Name,string Description,string Version,string Source);
    private OfflineExample? skillExample;

    // Read only the exact independently verified, non-installable QA fixture.
    // This does not participate in release builds or extension configuration.
    private static OfflineExample PreviewExample(byte[] data, string locale)
    {
        if (Convert.ToHexString(System.Security.Cryptography.SHA256.HashData(data))!=
            "C70039DA1A2F3BA2CCBBAC6BCB49A268F8CF0A852B53A5040B7CBAD2484F892A") throw new InvalidDataException();
        var item=JsonNode.Parse(data)!;
        var offer=item["targets"]!["windows"]!;
        if (offer["installable"]!.GetValue<bool>() || offer["minimumAppVersion"]!=null ||
            item["localOnly"]!.GetValue<bool>()!=true) throw new InvalidDataException();
        return new(item["name"]![locale]!.GetValue<string>(),item["description"]![locale]!.GetValue<string>(),
            item["version"]!.GetValue<string>(),item["source"]!["repository"]!.GetValue<string>()+" · "+item["version"]!.GetValue<string>());
    }

    private async Task CheckExtensionEditor(Action<string, Window?> capture)
    {
        if (!Program.Smoke || ShowActivated || app.Active != null || app.Link != null || prefs.Models.Count != 0)
            throw new InvalidOperationException("Expected isolated first launch");
        var lang = Environment.GetEnvironmentVariable("FLOE_TEST_EXTENSION_EDITOR");
        prefs.Chinese = lang == "zh";
        prefs.Theme = prefs.Chinese ? "Light" : "Dark";
        prefs.Notifications = false;
        Program.ApplyTheme(prefs);
        LayoutApp();
        void Check(bool ok, string label)
        {
            if (!ok) throw new InvalidDataException(label);
            File.AppendAllText(Path.Combine(db.DirectoryPath, "editor.log"), "PASS " + lang + " " + label + "\n");
        }
        async Task Wait(string label, Func<bool> ready)
        {
            for (int i=0; !ready(); i++)
            {
                if (i > 140) throw new TimeoutException(label);
                await Task.Delay(25);
            }
            await Task.Delay(180);
        }
        var unsafeDraft = new ExtensionDraft(
            """{"skills":[],"mcp":[{"name":"Example","url":"https://user@example.invalid/mcp"}]}""", ExtensionDraft.Empty);
        bool refused = false;
        try { unsafeDraft.Toggle(unsafeDraft.Entries().Single(), ExtensionDraft.Empty); }
        catch { refused = true; }
        Check(refused && !unsafeDraft.Editable && !unsafeDraft.Paused.Contains("example.invalid"),
            "a new invalid entry cannot bypass validation via disable");
        var folder = Directory.CreateDirectory(Path.Combine(db.DirectoryPath, "report-reader"));
        var file = Path.Combine(folder.FullName, "SKILL.md");
        string original = "---\nname: report-reader\ndescription: Test file\n---\nSynthetic reference material.";
        File.WriteAllText(file, original);
        var other = Path.Combine(Directory.CreateDirectory(Path.Combine(db.DirectoryPath, "missing")).FullName, "SKILL.md");
        var legacy = new JsonObject
        {
            ["skills"] = new JsonArray(other),
            ["mcp"] = new JsonArray(new JsonObject { ["name"] = "Docs", ["url"] = "https://example.invalid/tools" },
                new JsonObject { ["name"] = "Other", ["url"] = "https://example.invalid/new", ["future"] = "unknown-marker" })
        };
        prefs.Extensions = legacy.ToJsonString();
        db.Save(prefs);
        input.Text = "unsent task";
        input.SelectionStart = 0;
        input.SelectionEnd = 6;
        await Task.Delay(200);
        async Task<Window> Open()
        {
            await PressDesktopButton(this.GetLogicalDescendants().OfType<Button>()
                .Single(b => AutomationProperties.GetAutomationId(b) == "sidebar.settings"));
            await Wait("settings", () => OwnedWindows.Count == 1);
            var modal = OwnedWindows.Single();
            modal.Width = prefs.Chinese ? 850 : 570;
            modal.Height = prefs.Chinese ? 670 : 430;
            await Task.Delay(180);
            await PressDesktopButton((Button)SettingsTarget(modal, "page.3")!);
            await Wait("skills", () => SettingsTarget(modal, "addSkill") != null && SettingsTarget(modal,"extensions")==null);
            Check(!modal.ShowActivated && modal.Bounds.Width == (prefs.Chinese ? 850 : 570), "isolated settings window");
            return modal;
        }
        if (Environment.GetEnvironmentVariable("FLOE_TEST_SKILL_PREVIEW") is { Length:>0 } preview)
        {
            byte[] data=File.ReadAllBytes(preview);
            skillExample=PreviewExample(data,prefs.Chinese ? "zh-Hans":"en");
            data[0]^=1;
            try { PreviewExample(data,"en"); throw new InvalidOperationException(); }
            catch (InvalidDataException) { Check(true,"preview digest mismatch rejected"); }
        }
        var w = await Open();
        TControl Id<TControl>(string key) where TControl : Control =>
            SettingsTarget(w, key) as TControl ?? throw new InvalidDataException("Missing " + key);
        async Task Click(string key)
        {
            await PressDesktopButton(Id<Button>(key));
            await Task.Delay(220);
        }
        async Task Section(bool skills)
        {
            string page = skills ? "page.3" : "page.4";
            if (!Id<Button>(page).IsEffectivelyVisible)
            {
                await Click("back");
                await Wait("category picker",()=>Id<Button>(page).IsEffectivelyVisible);
            }
            await Click(page);
            await Wait("select section",()=>SettingsTarget(w,skills ? "addSkill" : "extensions") is { IsEffectivelyVisible:true });
            Check(SettingsTarget(w,skills ? "extensions" : "addSkill")==null && w.OwnedWindows.Count==0,
                skills ? "skills only, no new window" : "connectors only, no new window");
        }
        async Task Save()
        {
            await PressDesktopButton(w.GetLogicalDescendants().OfType<Button>().Single(b => b.Content as string == T("保存", "Save")));
            await Wait("saved", () => OwnedWindows.Count == 0);
        }
        if (skillExample!=null)
        {
            capture(lang+"-discovery",w);
            await Click("skillPreview");
            Check(Id<TextBlock>("skillName").Text==skillExample.Name && w.OwnedWindows.Count==0 &&
                Id<TextBlock>("skillState").Text!.Contains("Windows") && SettingsTarget(w,"removeSkill")==null,
                "read-only example missing Windows offer has no actions");
            capture(lang+"-example",w);
            w.RaiseEvent(new KeyEventArgs { RoutedEvent=KeyDownEvent, Key=Key.Escape });
            await Wait("example returns",()=>Id<Button>("skillPreview").IsFocused);
            Check(db.Load().Extensions==legacy.ToJsonString(),"preview cannot install");
        }
        await Click("skills.on.0.view");
        Check(Id<TextBlock>("skills.on.0.status").Text!.Contains("SKILL.md") && SettingsTarget(w,"skillName")==null,
            "missing file does not open stale details");
        await Click("skills.on.0.check");
        Check(Id<TextBlock>("skills.on.0.status").Text!.Contains("SKILL.md"), "missing file identified");
        capture(lang+"-skills", w);
        var staleSkill=Id<Button>("skills.on.0.toggle");
        await Section(false);
        staleSkill.RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
        await Click("mcp.on.0.check");
        Check(Id<TextBlock>("mcp.on.0.status").Text == T("配置有效，尚未连接。", "Valid settings. Not connected."),
            "MCP offline validation");
        Check(!w.GetLogicalDescendants().OfType<TextBox>().Any(x => x.Text?.Contains("unknown-marker") == true),
            "unknown legacy fields not displayed");
        capture(lang + "-legacy", w);
        await Click("mcp.on.1.toggle");
        await Section(true);
        await Click("skills.on.0.toggle");
        skillFixture = file;
        await Click("addSkill");
        await Wait("added", () => SettingsTarget(w,"skills.on.0.toggle") != null);
        await Click("skills.on.0.view");
        await Wait("local details",()=>SettingsTarget(w,"skillName")!=null);
        Check(Id<TextBlock>("skillName").Text=="report-reader" && w.OwnedWindows.Count==0 &&
            !w.GetLogicalDescendants().OfType<TextBlock>().Any(x=>x.Text?.Contains("Synthetic reference")==true),
            "local metadata shown without skill body");
        capture(lang+"-local",w);
        await Click("removeSkill");
        await Wait("confirmation",()=>w.OwnedWindows.Count==1);
        var confirm=w.OwnedWindows.Single();
        Check(!confirm.ShowActivated,"confirmation stays nonactivating");
        confirm.RaiseEvent(new KeyEventArgs { RoutedEvent=KeyDownEvent,Key=Key.Escape });
        await Wait("cancel remove",()=>w.OwnedWindows.Count==0);
        Check(Id<TextBlock>("skillName").IsEffectivelyVisible && File.ReadAllText(file)==original,"cancel returns to detail with original intact");
        await Click("back");
        Check(Id<Button>("skills.on.0.view").IsFocused,"back restores original skill row");
        await Click("skills.on.0.check");
        Check(Id<TextBlock>("skills.on.0.status").Text == T("技能文件有效。", "Valid skill file."), "local skill checked");
        await Click("addSkill");
        Check(Id<TextBlock>("skillStatus").IsVisible && SettingsTarget(w,"skills.on.1.toggle") == null, "duplicate path refused");
        await Section(false);
        Id<TextBox>("extensions").Text = "docs";
        Id<TextBox>("mcpURL").Text = "https://example.invalid/other";
        await Click("addServer");
        Check(Id<TextBlock>("extensionStatus").IsVisible && SettingsTarget(w,"mcp.on.1.toggle") == null, "duplicate MCP name refused");
        Id<TextBox>("extensions").Text = "Help";
        Id<TextBox>("mcpURL").Text = "https://example.invalid/help?private=1";
        await Click("addServer");
        Check(Id<TextBlock>("extensionStatus").IsVisible && SettingsTarget(w,"mcp.on.1.toggle") == null, "query-bearing URL refused");
        Id<TextBox>("mcpURL").Text = "https://help.invalid/tools";
        await Click("addServer");
        Check(Id<TextBox>("extensions").Text is "" or null && db.Load().Extensions == legacy.ToJsonString(),
            "add staged without persistence");
        await Click("mcp.on.1.toggle");
        await Save();
        var saved = db.Load();
        var active = ExtensionConfig.Parse(saved.Extensions, false);
        Check(active.Skills.Single().Path == file && active.McpServers.Single().Name == "Docs" &&
            saved.PausedExtensions.Contains("unknown-marker") && saved.PausedExtensions.Contains("Help"),
            "save enabled portion separately, unknown data preserved");
        Check(input.Text == "unsent task" && input.SelectedText == "unsent", "draft and selection untouched");
        w = await Open();
        capture(lang + "-reopen", w);
        await Click("skills.off.0.toggle");
        Check(SettingsTarget(w, "skills.on.1.toggle") == null, "missing skill not restored");
        await Section(false);
        await Click("mcp.off.0.toggle");
        Check(SettingsTarget(w, "mcp.on.1.toggle") == null, "unknown MCP entry not activated");
        await Click("mcp.off.1.toggle");
        Check(SettingsTarget(w, "mcp.on.1.toggle") != null, "valid server restored");
        await Section(true);
        await Click("skills.on.0.toggle");
        w.Close();
        await Wait("cancel", () => OwnedWindows.Count == 0);
        Check(db.Load().Extensions == saved.Extensions && db.Load().PausedExtensions == saved.PausedExtensions, "cancel does not commit");
        w = await Open();
        await Section(false);
        await Click("mcp.off.1.toggle");
        await Section(true);
        await Click("skills.on.0.toggle");
        await Save();
        Check(ExtensionConfig.Parse(db.Load().Extensions, false) is { Skills.Count: 0, McpServers.Count: 2 },
            "disable skill without removing file or other servers");
        w = await Open();
        await Click("skills.off.1.toggle");
        await Click("skills.on.0.check");
        capture(lang + "-restored", w);
        await Save();
        Check(File.ReadAllText(file) == original && !File.Exists(other) && db.Load().PausedExtensions.Contains("unknown-marker"),
            "original files and inactive records unchanged");
        w=await Open();
        await Click("skills.on.0.view");
        await Wait("saved details",()=>SettingsTarget(w,"removeSkill")!=null);
        await Click("removeSkill");
        await Wait("remove",()=>w.OwnedWindows.Count==1);
        await PressDesktopButton(w.OwnedWindows.Single().GetLogicalDescendants().OfType<Button>()
            .Single(b=>b.Content as string==T("确认","Confirm")));
        await Wait("staged removal",()=>SettingsTarget(w,"skills.on.0.view")==null && SettingsTarget(w,"skillName")==null);
        Check(File.ReadAllText(file)==original && ExtensionConfig.Parse(db.Load().Extensions,false).Skills.Count==1,
            "removal only changes draft until save");
        w.Close();
        await Wait("cancel staged removal",()=>OwnedWindows.Count==0);
        int approvals = 0;
        await using var service = new ExtensionService(Path.Combine(db.DirectoryPath,"Extensions"),
            (_, _) => { approvals++; return Task.FromResult(false); });
        await service.ConfigureAsync(db.Load().Extensions, CancellationToken.None);
        Check(approvals == 2 && service.Describe("agent").Count == 1 && service.Describe("plan").Count == 0 &&
            service.Describe("chat").Count == 0, "real service respects existing discovery denial and modes");
        Check(await service.ExecuteAsync("skill.read",new JsonObject { ["skill"] = "report-reader" }, "agent",
            CancellationToken.None) == original && app.Active == null, "restored skill is plain text");
    }
}
#endif
