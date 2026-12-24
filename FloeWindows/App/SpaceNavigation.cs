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
        Task ProjectTasks()
        {
            if (Current() && !BlockPageChange(() => _ = ProjectTasks()))
            {
                BeginPage();
                ResetHistory();
                centerQuery.Text="";
                centerRoot = root;
                centerPage = CenterPage.All;
                LoadThreads();
            }
            return Task.CompletedTask;
        }
        menu.Items.Add(Item(T("项目任务","Project tasks"), ProjectTasks));
        menu.Items.Add(Item(T("浏览文件","Browse files"), () => Current() ? ShowSpace(root) : Task.CompletedTask));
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
            var editor = pendingOfficeEditor?.Invoke();
            var name = (await InputDialog(T("项目显示名称","Project display name"),prior))?.Trim();
            RefocusDocument(editor);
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
}
