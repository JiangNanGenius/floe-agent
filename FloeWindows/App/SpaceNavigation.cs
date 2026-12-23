// SPDX-License-Identifier: MPL-2.0
using Avalonia.Automation;
using Avalonia.Input;
using Avalonia.Platform.Storage;
using System.Diagnostics;
using Avalonia.VisualTree;

namespace Floe.Windows;

internal sealed partial class Store
{
    // A desktop display name is not a filesystem rename or a change of identity.
    private static string LabelKey(string root) => "workspace.label/" +
        (OperatingSystem.IsWindows() ? root.ToUpperInvariant() : root);
    internal string WorkspaceName(string root) => Get(LabelKey(root)) ?? Path.GetFileName(root);
    internal void LabelWorkspace(string root, string name) => Set(LabelKey(root), name);
    internal bool RenameHistory(Conversation item, string title) =>
        Exec("UPDATE threads SET title=@p0 WHERE id=@p1 AND title=@p2 AND run IS @p3 AND outcome IS NOT 'running'",
            title, item.Id, item.Title, item.Run) == 1;
    internal bool DeleteHistory(Conversation item) =>
        Exec("DELETE FROM threads WHERE id=@p0 AND title=@p1 AND run IS @p2 AND outcome IS NOT 'running'",
            item.Id, item.Title, item.Run) == 1;
}

internal sealed partial class Workbench
{
    private string WorkspaceLabel(string root) => db.WorkspaceName(root);
    private string? centerRoot;

    private void ProjectActions(Button row, string root, Func<Task> start)
    {
        bool Current() => row.IsAttachedToVisualTree() && !closing && !Exiting &&
            WorkspaceRoots().Contains(root,WorkspaceFolder.Paths);
        var menu = new ContextMenu();
        menu.Items.Add(Item(T("项目任务","Project tasks"), () =>
        {
            if (Current())
            {
                DiscardTemporaryChat();
                ResetHistory();
                centerRoot = root;
                centerPage = CenterPage.All;
                LoadThreads();
            }
            return Task.CompletedTask;
        }));
        menu.Items.Add(Item(T("浏览文件","Browse files"), () => Current() ? BrowseWorkspace(root,this) : Task.CompletedTask));
        menu.Items.Add(Item(T("在文件管理器中打开","Show in File Explorer"), () =>
        {
            if (Current())
            {
                var folder = new WorkspaceFolder(root);
                Process.Start(new ProcessStartInfo(folder.Root) { UseShellExecute = true });
            }
            return Task.CompletedTask;
        }));
        menu.Items.Add(Item(T("新建任务","New task"), () => Current() ? start() : Task.CompletedTask));
        menu.Items.Add(Item(T("重命名项目","Rename project"), async () =>
        {
            if (!Current()) return;
            var prior = WorkspaceLabel(root);
            var name = (await InputDialog(T("项目显示名称","Project display name"),prior))?.Trim();
            if (string.IsNullOrEmpty(name) || name == prior || WorkspaceLabel(root) != prior ||
                !WorkspaceRoots().Contains(root,WorkspaceFolder.Paths) || closing || Exiting) return;
            if (name.Length > 100 || name.Any(char.IsControl))
            {
                Notice(T("请输入 100 字以内的单行名称。","Use a single line of up to 100 characters."),true);
                return;
            }
            db.LabelWorkspace(root,name);
            LayoutApp();
        }));
        row.ContextMenu = menu;
    }

    private sealed partial class ToolboxPane
    {
        private void InstallSpace(Grid tools)
        {
            var panel = GridOf("*","Auto,*");
            var header = GridOf("*,Auto,*");
            header.Margin = new(14,10);
            Place(panel,header);
            var back = Place(header,Action("space-back",L("返回","Back"),Window.Close));
            back.HorizontalAlignment = HorizontalAlignment.Left;
            var holder = Place(panel,new ContentControl
            {
                HorizontalContentAlignment = HorizontalAlignment.Stretch,
                VerticalContentAlignment = VerticalAlignment.Stretch
            },0,1);
            var rootList = new StackPanel { Spacing=6,Margin=new(24,16),MaxWidth=720 };
            var files = new ScrollViewer { Content=rootList };
            var title = GridOf("*,Auto");
            Place(title,w.Text(L("工作区","Workspaces"),19,true)).VerticalAlignment=VerticalAlignment.Center;
            rootList.Children.Add(title);
            var rows = new StackPanel { Spacing=5 };
            rootList.Children.Add(rows);
            void Reload()
            {
                rows.Children.Clear();
                foreach (var root in w.WorkspaceRoots())
                {
                    string name = w.WorkspaceLabel(root);
                    var row = Named(w.Nav("folder",name,()=>w.BrowseWorkspace(root,Window)),
                        "space-root-"+rows.Children.Count,name);
                    row.CornerRadius = new(10);
                    var label = new StackPanel { Spacing=3 };
                    label.Children.Add(w.Single(name,15,true));
                    var path = w.Single(Path.Combine(Path.GetFileName(Path.GetDirectoryName(root)) ?? "", Path.GetFileName(root)),12); path.Foreground=w.Muted;
                    label.Children.Add(path);
                    var line = GridOf("32,*");
                    Place(line,w.Glyph("folder")).VerticalAlignment=VerticalAlignment.Center;
                    Place(line,label,1);
                    row.Content=line;
                    row.Background=w.PanelColor;
                    ToolTip.SetTip(row,root);
                    rows.Children.Add(row);
                }
                if (rows.Children.Count==0) rows.Children.Add(w.Text(L("暂无工作区","No workspaces yet")));
            }
            var add = Place(title,w.IconAction("plus",L("添加工作区","Add workspace"),async () =>
            {
                var picks = await Window.StorageProvider.OpenFolderPickerAsync(new() { AllowMultiple=false });
                if (closed || holder.Content != files || picks.FirstOrDefault()?.TryGetLocalPath() is not { } root) return;
                if (!WorkspaceFolder.LocalName(root,out var normalized))
                {
                    w.Notice(L("请选择本地项目文件夹。","Choose a local project folder."),true);
                    return;
                }
                w.db.RememberLocalRoot(normalized);
                Reload();
                w.LoadThreads();
            }),1);
            AutomationProperties.SetAutomationId(add,"space.add");
            Reload();
            var tabs=Row();
            Button fileTab = null!, toolTab = null!;
            fileTab=Action("space-files",L("文件","Files"),()=>Show(false));
            toolTab=Action("space-tools",L("工具箱","Toolbox"),()=>Show(true));
            tabs.Spacing=2; tabs.Children.Add(fileTab); tabs.Children.Add(toolTab);
            Place(header,w.Box(tabs,w.PanelColor,3,12),1);
            void Show(bool showTools)
            {
                if (closed) return;
                Cancel();
                holder.Content=showTools?tools:files;
                fileTab.Background=showTools?Brushes.Transparent:Blue;
                fileTab.Foreground=showTools?w.Ink:Brushes.White;
                toolTab.Background=showTools?Blue:Brushes.Transparent;
                toolTab.Foreground=showTools?Brushes.White:w.Ink;
            }
            Window.Content=panel;
            Show(false);
            Window.AddHandler(KeyDownEvent, (_,e) =>
            {
                if (!e.Handled && e.Key == Key.Tab && e.KeyModifiers == KeyModifiers.Control)
                {
                    Show(holder.Content==files);
                    (holder.Content==files?fileTab:toolTab).Focus();
                    e.Handled=true;
                }
            }, Avalonia.Interactivity.RoutingStrategies.Tunnel);
        }
    }
}
