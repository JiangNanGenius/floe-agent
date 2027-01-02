// SPDX-License-Identifier: MPL-2.0
using Avalonia.Automation;
using Avalonia.Platform.Storage;
using Floe.Windows.Extensions;
using System.Text.Json.Nodes;

namespace Floe.Windows;

internal sealed partial class Workbench
{
    internal static bool SensitiveExtensionValue(string value) =>
        SensitiveTaskText(Uri.UnescapeDataString(value));

    private sealed class ExtensionEditor
    {
        private readonly Workbench host;
        private readonly Window owner;
        private readonly SettingsNavigation navigation;
        private readonly TextBox address = new() { Watermark = "https://…", IsUndoEnabled = false };
        private readonly TextBox raw = new() { AcceptsReturn = true, MinHeight = 85, MaxHeight = 165,
            TextWrapping = TextWrapping.Wrap, IsUndoEnabled = false };
        private readonly Expander advanced;
        private readonly StackPanel rows = new() { Spacing = 8 };
        private readonly StackPanel servers = new() { Spacing = 8 };
        private readonly TextBlock skillNotice, serverNotice;
        private readonly string original, originalPaused;
        private ExtensionDraft? draft;
        private int generation, revisionNumber, mount;
        private string paused;
        private bool filling;
        internal readonly TextBox Name = new();
        internal Control Skills { get; }
        internal Control Connectors { get; }
        internal (int, string?, string?, string?) State => (generation, raw.Text, Name.Text, address.Text);

        private string T(string zh, string en) => host.T(zh, en);
        private static TControl Mark<TControl>(TControl item, string id) where TControl : Control
        {
            AutomationProperties.SetAutomationId(item, "settings." + id);
            return item;
        }

        internal ExtensionEditor(Workbench host, Window owner, SettingsNavigation navigation)
        {
            this.host = host;
            this.owner = owner;
            this.navigation = navigation;
            original = host.prefs.Extensions;
            paused = originalPaused = host.prefs.PausedExtensions;
            Name.Watermark = T("服务器名称", "Server name");
            AutomationProperties.SetName(Name, Name.Watermark);
            AutomationProperties.SetName(address, T("MCP 地址", "MCP URL"));
            Mark(address, "mcpURL");
            skillNotice = Mark(host.Text("", 13), "skillStatus");
            serverNotice = Mark(host.Text("", 13), "extensionStatus");
            var add = Mark(host.Do(T("添加服务器", "Add server"), AddServer), "addServer");
            var pick = Mark(host.ButtonOf(T("添加本地技能", "Add local skill"), Pick), "addSkill");
            advanced = new Expander { Header = T("高级 · 技能和连接器配置", "Advanced · Skills and connectors"),
                HorizontalAlignment = HorizontalAlignment.Stretch, Content = Mark(raw, "extensionJSON") };
            var actions = new StackPanel { Spacing = 8, Children = {
                host.Text(T("MCP 服务器", "MCP server"), 14, true), Name, address, add,
                host.Text(T("仅检查配置。连接与调用仍需审批。", "Checks are offline. Connections and calls require approval."), 12)
            }};
            Skills = new StackPanel { Spacing = 10, Children = { pick, rows, skillNotice }};
            Connectors = new StackPanel { Spacing = 10, Children = { servers, host.Group(actions), advanced, serverNotice }};
            Skills.DetachedFromVisualTree += (_, _) => mount++;
            Connectors.DetachedFromVisualTree += (_, _) => mount++;
            navigation.SectionHidden += () => mount++;
            try { draft = new(original, originalPaused); }
            catch { actions.IsEnabled = pick.IsEnabled = false; }
            Render();
            raw.PropertyChanged += (_, e) =>
            {
                if (filling || e.Property != TextBox.TextProperty) return;
                generation++;
                revisionNumber++;
                try { draft = new(raw.Text ?? "", paused); }
                catch { draft = null; }
                Render(fromEditor: true);
            };
        }

        private void Report(string message)
        {
            var notice = TopLevel.GetTopLevel(Connectors) == owner ? serverNotice : skillNotice;
            notice.Text = message;
            notice.IsVisible = message.Length != 0;
            if (notice.IsVisible) Dispatcher.UIThread.Post(() =>
            {
                if (notice.IsEffectivelyVisible && owner.IsVisible) notice.BringIntoView();
            }, DispatcherPriority.Loaded);
        }

        private string Problem => T("请检查技能路径、服务器名称和 HTTPS 地址。名称和路径不能重复。",
            "Check the skill path, server name and HTTPS URL. Names and paths must be unique.");
        private string FileProblem => T("请检查本地 SKILL.md 文件、权限和格式。", "Check the local SKILL.md file, permissions and format.");

        internal bool Prepare(out string enabled, out string disabled, out string error)
        {
            enabled = original;
            disabled = originalPaused;
            error = "";
            if (!string.IsNullOrWhiteSpace(Name.Text) || !string.IsNullOrWhiteSpace(address.Text))
            {
                error = T("请添加服务器或清空待添加内容。", "Add the server or clear the pending entry.");
                return false;
            }
            if (generation == 0) return true;
            try
            {
                if (draft == null) throw new InvalidDataException();
                draft.ValidateActive();
                enabled = draft.Active;
                disabled = draft.Paused;
                return true;
            }
            catch { error = Problem; return false; }
        }

        private void AddServer()
        {
            if (!Current(revisionNumber,mount,false)) return;
            try
            {
                if (draft == null) throw new InvalidDataException();
                var name = Name.Text?.Trim();
                var url = address.Text?.Trim();
                draft.Add("mcp", new JsonObject { ["name"] = name, ["url"] = url });
                Name.Clear();
                address.Clear();
                Changed();
            }
            catch { Report(Problem); }
        }

        private bool Current(int revision, int view, bool skill = true)
        {
            var section = skill ? Skills : Connectors;
            return owner.IsVisible && section.IsEffectivelyVisible && TopLevel.GetTopLevel(section) == owner &&
                revisionNumber == revision && view == mount && !host.Exiting;
        }

        private async Task Pick()
        {
            int revision = revisionNumber, view = mount;
            if (!Current(revision,view)) return;
            try
            {
#if DEBUG
                if (Program.Smoke)
                {
                    if (host.skillFixture != null) await AddSkill(host.skillFixture);
                    return;
                }
#endif
                var files = await owner.StorageProvider.OpenFilePickerAsync(new()
                {
                    AllowMultiple = false, Title = T("选择 SKILL.md", "Choose SKILL.md"),
                    FileTypeFilter = [new FilePickerFileType("SKILL.md") { Patterns = ["SKILL.md"] }]
                });
                if (!Current(revision, view) || files.Count == 0) return;
                if (files[0].TryGetLocalPath() is not { } path) throw new InvalidDataException();
                await AddSkill(path);
            }
            catch { if (Current(revision, view)) Report(FileProblem); }
        }

        private async Task AddSkill(string path)
        {
            int revision = revisionNumber, view = mount;
            try
            {
                var entry = new ExtensionDraft.Entry(false, "skills", -1, JsonValue.Create(path));
                ExtensionDraft.Inspect(entry);
                await Task.Run(() => ExtensionDraft.CheckSkill(path));
                if (!Current(revision, view) || draft == null) return;
                draft.Add("skills", entry.Value);
                Changed();
            }
            catch { if (Current(revision, view)) Report(FileProblem); }
        }

        private string filter = "";
        internal void Filter(string query)
        {
            filter = query;
            foreach (var row in rows.Children.Concat(servers.Children))
                row.IsVisible = row.Tag is not string text || text.Contains(query,StringComparison.OrdinalIgnoreCase);
        }

        internal bool HasGuide(WindowsGuide guide) => draft?.Entries().Any(e =>
            e.Kind=="skills" && e.Value is JsonValue value && value.TryGetValue<string>(out var path) &&
            path==guide.Reference) == true;

        internal bool Install(WindowsGuide guide)
        {
            if (draft==null || HasGuide(guide)) return false;
            try
            {
                draft.Add("skills",JsonValue.Create(guide.Reference));
                Changed();
                return true;
            }
            catch { return false; }
        }

        private void Changed()
        {
            ++generation;
            ++revisionNumber;
            paused = draft!.Paused;
            Render();
        }

        // Metadata only. No SKILL.md instructions, transport or tools are run here.
        private void Details(Button source, string name, string summary, string origin, string state,
            ExtensionDraft.Entry? local = null)
        {
            if (!source.IsEffectivelyVisible || navigation.InChild || !owner.IsVisible) return;
            var page = new StackPanel { Margin=new(20), Spacing=12, Children={
                Mark(host.Text(name,19,true),"skillName"), host.Text(origin,13),
                host.Group(host.Text(summary,14)), Mark(host.Text(state,14),"skillState")
            }};
            void Back()
            {
                navigation.CloseChild();
                if (source.IsEffectivelyVisible) source.Focus();
            }
            if (local is { } entry)
            {
                int revision=revisionNumber;
                bool CurrentDetail() => revision == revisionNumber && owner.IsVisible && !host.Exiting &&
                    navigation.InChild && page.IsEffectivelyVisible && TopLevel.GetTopLevel(page) == owner;
                Button remove = null!;
                remove = Mark(host.ButtonOf(T("移除技能","Remove skill"), async () =>
                {
                    if (!CurrentDetail() || owner.OwnedWindows.Count != 0) return;
                    bool confirmed = await host.ConfirmIn(owner,T($"从配置中移除“{name}”？原文件会保留。",
                        $"Remove “{name}” from settings? The file will be kept."), focusCancel: true);
                    if (!CurrentDetail() || draft == null) return;
                    if (!confirmed) { remove.Focus(); return; }
                    draft.RemoveSkill(entry);
                    navigation.CloseChild();
                    Changed();
                    Report(T("保存后移除，原文件会保留。","Save to remove the skill. The file will be kept."));
                }),"removeSkill");
                page.Children.Add(remove);
            }
            navigation.Push(new ScrollViewer { Content=page },Back,()=>{});
        }

        private void Render(bool fromEditor = false)
        {
            rows.Children.Clear();
            servers.Children.Clear();
            skillNotice.IsVisible = serverNotice.IsVisible = false;
            if (!fromEditor)
            {
                filling = true;
                advanced.IsVisible = draft?.Editable == true;
                raw.Text = advanced.IsVisible ? draft!.Active : "";
                filling = false;
            }
            if (draft == null)
            {
                skillNotice.Text = serverNotice.Text =
                    T("无法读取配置，原设置已保留。", "Could not read configuration. Original settings retained.");
                skillNotice.IsVisible = serverNotice.IsVisible = true;
                return;
            }
#if DEBUG
            if (Program.Smoke && host.skillExample is { } example)
            {
                Button read = null!;
                read = Mark(host.Do(T("查看","View"),()=>Details(read,example.Name,example.Description,
                    example.Source,T("此技能暂未提供桌面版。缺少 Windows 平台声明。",
                        "This skill is not available on desktop yet. Windows is not listed in its manifest."))),"skillPreview");
                rows.Children.Add(host.Group(host.Text(T("发现","Discover"),14,true),
                    host.Text(example.Name+" · "+example.Version),host.Text(example.Description,13),read));
            }
#endif
            int revision = revisionNumber;
            // Two different rows can be loading before the first detail page opens.
            int latestView = 0;
            foreach (var entry in draft.Entries())
            {
                bool skill = entry.Kind == "skills";
                string id = $"{entry.Kind}.{(entry.Enabled ? "on" : "off")}.{entry.Index}";
                string title = (skill ? T("技能", "Skill") : "MCP") + " " + (entry.Index + 1);
                string detail = T("配置无效", "Invalid configuration");
                string? path = null;
                try
                {
                    var one = ExtensionDraft.Inspect(entry);
                    if (skill)
                    {
                        path = one.Skills[0].Path;
                        var parent = Path.GetFileName(Path.GetDirectoryName(path));
                        if (!string.IsNullOrEmpty(parent) && !SensitiveTaskText(parent)) title = parent;
                        detail = "SKILL.md";
                        if (WindowsSkillHub.Find(path) is { } guide)
                        {
                            title = T(guide.Zh,guide.En);
                            detail = T(guide.SummaryZh,guide.SummaryEn);
                        }
                    }
                    else
                    {
                        var server = one.McpServers[0];
                        if (!SensitiveTaskText(server.Name)) title = server.Name;
                        detail = server.Url.Host;
                    }
                }
                catch { /* Unsupported entries stay intact, with no raw data in diagnostics. */ }
                var result = Mark(host.Text(detail, 13), id + ".status");
                var check = Mark(host.ButtonOf(T("检查", "Check"), async () =>
                {
                    int view = mount;
                    if (!Current(revision, view, skill)) return;
                    try
                    {
                        var item = ExtensionDraft.Inspect(entry);
                        if (skill) await Task.Run(() => ExtensionDraft.CheckSkill(item.Skills[0].Path));
                        if (Current(revision, view, skill)) result.Text = skill
                            ? T("技能文件有效。", "Valid skill file.") : T("配置有效，尚未连接。", "Valid settings. Not connected.");
                    }
                    catch { if (Current(revision, view, skill)) result.Text = skill ? FileProblem : Problem; }
                }), id + ".check");
                var toggle = Mark(host.ButtonOf(entry.Enabled ? T("停用", "Disable") : T("启用", "Enable"), async () =>
                {
                    int view = mount;
                    if (!Current(revision, view, skill)) return;
                    try
                    {
                        if (!entry.Enabled && path != null) await Task.Run(() => ExtensionDraft.CheckSkill(path));
                        if (!Current(revision, view, skill)) return;
                        draft!.Toggle(entry, original);
                        Changed();
                    }
                    catch { if (Current(revision, view, skill)) result.Text = skill ? FileProblem : Problem; }
                }), id + ".toggle");
                var caption = host.Text(title, 14, true);
                var actions = Row(check,toggle);
                if (skill && path is { } file)
                {
                    Button view = null!;
                    view = Mark(host.ButtonOf(T("查看","View"), async () =>
                    {
                        int current=mount;
                        if (!Current(revision,current) || !view.IsEffectivelyVisible || !view.IsEnabled) return;
                        int request = ++latestView;
                        bool CurrentView() => request == latestView && Current(revision,current) && view.IsEffectivelyVisible;
                        view.IsEnabled=false;
                        try
                        {
                            var metadata=await Task.Run(()=>ExtensionDraft.ReadLocalSkill(file));
                            if (!CurrentView()) return;
                            if (result.Text == FileProblem) result.Text = detail;
                            view.Content = T("查看","View");
                            var guide = WindowsSkillHub.Find(file);
                            Details(view, guide!=null || SensitiveExtensionValue(metadata.Name) ? title : metadata.Name,
                                SensitiveExtensionValue(metadata.Description) ? T("描述已隐藏","Description hidden") : metadata.Description,
                                guide!=null ? "Skill Hub · Windows" : T("本地技能","Local skill")+" · SKILL.md",
                                entry.Enabled ? T("已启用","Enabled") : T("已停用","Disabled"),entry);
                        }
                        catch
                        {
                            if (!CurrentView()) return;
                            result.Text = FileProblem;
                            view.Content = T("重试","Retry");
                        }
                        finally { view.IsEnabled=true; }
                    }),id+".view");
                    actions.Children.Insert(0,view);
                }
                if (!skill)
                {
                    actions.Children.Add(Mark(host.ButtonOf(T("移除","Remove"),async () =>
                    {
                        int view = mount;
                        if (!Current(revision,view,false) || owner.OwnedWindows.Count!=0) return;
                        if (!await host.ConfirmIn(owner,T($"移除服务器“{title}”？",$"Remove server “{title}”?"),focusCancel:true)
                            || !Current(revision,view,false)) return;
                        try { draft!.Remove(entry); Changed(); }
                        catch { Report(Problem); }
                    }),id+".remove"));
                }
                var row = new StackPanel { Spacing = 4, Children = { caption, result, actions }};
                if (!entry.Enabled) caption.Text += T(" · 已停用", " · Disabled");
                var group = host.Group(row);
                group.Tag = title+" "+detail;
                (skill ? rows : servers).Children.Add(group);
            }
            Filter(filter);
        }
    }
}
