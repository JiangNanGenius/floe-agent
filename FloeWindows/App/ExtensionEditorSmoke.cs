// SPDX-License-Identifier: MPL-2.0
#if DEBUG
using Avalonia.Automation;
using Avalonia.LogicalTree;
using Floe.Windows.Extensions;
using System.Text.Json.Nodes;

namespace Floe.Windows;

internal sealed partial class Workbench
{
    private string? skillFixture;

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
            await Wait("extensions", () => SettingsTarget(modal, "extensions") != null);
            Check(!modal.ShowActivated && modal.Bounds.Width == (prefs.Chinese ? 850 : 570), "isolated settings window");
            return modal;
        }
        var w = await Open();
        TControl Id<TControl>(string key) where TControl : Control =>
            SettingsTarget(w, key) as TControl ?? throw new InvalidDataException("Missing " + key);
        async Task Click(string key)
        {
            await PressDesktopButton(Id<Button>(key));
            await Task.Delay(220);
        }
        async Task Save()
        {
            await PressDesktopButton(w.GetLogicalDescendants().OfType<Button>().Single(b => b.Content as string == T("保存", "Save")));
            await Wait("saved", () => OwnedWindows.Count == 0);
        }
        await Click("skills.on.0.check");
        Check(Id<TextBlock>("skills.on.0.status").Text!.Contains("SKILL.md"), "missing file identified");
        await Click("mcp.on.0.check");
        Check(Id<TextBlock>("mcp.on.0.status").Text == T("配置有效，尚未连接。", "Valid settings. Not connected."),
            "MCP offline validation");
        Check(!w.GetLogicalDescendants().OfType<TextBox>().Any(x => x.Text?.Contains("unknown-marker") == true),
            "unknown legacy fields not displayed");
        capture(lang + "-legacy", w);
        await Click("mcp.on.1.toggle");
        await Click("skills.on.0.toggle");
        skillFixture = file;
        await Click("addSkill");
        await Wait("added", () => SettingsTarget(w,"skills.on.0.toggle") != null);
        await Click("skills.on.0.check");
        Check(Id<TextBlock>("skills.on.0.status").Text == T("技能文件有效。", "Valid skill file."), "local skill checked");
        await Click("addSkill");
        Check(Id<TextBlock>("extensionStatus").IsVisible && SettingsTarget(w,"skills.on.1.toggle") == null, "duplicate path refused");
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
        await Click("mcp.off.0.toggle");
        Check(SettingsTarget(w, "mcp.on.1.toggle") == null, "unknown MCP entry not activated");
        await Click("mcp.off.1.toggle");
        Check(SettingsTarget(w, "mcp.on.1.toggle") != null, "valid server restored");
        await Click("skills.on.0.toggle");
        w.Close();
        await Wait("cancel", () => OwnedWindows.Count == 0);
        Check(db.Load().Extensions == saved.Extensions && db.Load().PausedExtensions == saved.PausedExtensions, "cancel does not commit");
        w = await Open();
        await Click("mcp.off.1.toggle");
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
