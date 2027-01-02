// SPDX-License-Identifier: MPL-2.0
using System.Diagnostics;

namespace Floe.Windows;

internal sealed record RecentFile(string Root, long Stamp, string Relative);

internal sealed partial class Store
{
    internal void RememberPreview(WorkspaceFolder folder, string relative)
    {
        Exec("INSERT OR REPLACE INTO recent_files(root,stamp,relative) VALUES(@p0,@p1,@p2)",
            folder.Root,folder.Version,relative);
        Exec("DELETE FROM recent_files WHERE seq NOT IN (SELECT seq FROM recent_files ORDER BY seq DESC LIMIT 12)");
    }

    internal List<RecentFile> RecentFiles(IReadOnlyList<string> roots)
    {
        using var cmd = Cmd("SELECT root,stamp,relative FROM recent_files ORDER BY seq DESC LIMIT 12");
        using var reader = cmd.ExecuteReader();
        var items = new List<RecentFile>();
        while (reader.Read())
            if (roots.Contains(reader.GetString(0), WorkspaceFolder.Paths))
                items.Add(new(reader.GetString(0),reader.GetInt64(1),reader.GetString(2)));
        return items;
    }

    internal bool HasFileResults(Conversation task)
    {
        using var cmd = Cmd("""
            SELECT 1 FROM run_steps WHERE owner=@p0 AND run=@p1 AND state='completed'
                AND tool IN ('workspace.createFile','workspace.writeFile','workspace.applyPatch','web.download')
            """,task.Id,task.Run);
        return cmd.ExecuteScalar() != null;
    }
}

internal sealed partial class Workbench
{
    private Button fileResults = new();
    private MenuFlyout RecentMenu()
    {
        var menu = new MenuFlyout();
        menu.Opening += (_,_) =>
        {
            menu.Items.Clear();
            var roots = WorkspaceRoots();
            var labels = db.LocalLabels(roots);
            foreach (var entry in db.RecentFiles(roots))
                menu.Items.Add(Item(labels[entry.Root] + "  /  " + entry.Relative, () =>
                {
                    if (!inSpace || spaceTools || Exiting || closing || TemporaryChatActive ||
                        blockDocumentExit?.Invoke() == true) return Task.CompletedTask;
                    if (!WorkspaceRoots().Contains(entry.Root,WorkspaceFolder.Paths) ||
                        Store.PlanStamp(entry.Root) != entry.Stamp)
                    {
                        Notice(T("项目已更改或不可用。","Project changed or unavailable."), true);
                        return Task.CompletedTask;
                    }
                    CloseFiles();
                    spaceRoot = entry.Root;
                    RenderSpace(false,recent:entry);
                    return Task.CompletedTask;
                }));
            if (menu.Items.Count != 0 && roots.Count != 0) menu.Items.Add(new Separator());
            foreach (var root in roots.Take(6))
                menu.Items.Add(Item(labels[root], () =>
                {
                    if (inSpace && !spaceTools && WorkspaceRoots().Contains(root,WorkspaceFolder.Paths))
                        SwitchSpace(false,root);
                    return Task.CompletedTask;
                }));
            if (menu.Items.Count == 0)
                menu.Items.Add(new MenuItem { Header = T("暂无最近项目","No recent projects"), IsEnabled = false });
        };
        return menu;
    }

    private async Task OpenFileResults()
    {
        if (selected is not { Outcome: "completed" } task || !fileResults.IsEffectivelyVisible ||
            !db.HasFileResults(task) || db.InspectorScope(task,true) is not { } scope || !InspectorCurrent(task,scope) ||
            blockDocumentExit?.Invoke() == true) return;
        CloseFiles();
        await BrowseWorkspace(task.Root, showChanges:true);
    }

    private static void RevealFile(string path)
    {
        if (!OperatingSystem.IsWindows() || Program.Smoke) throw new IOException();
        var explorer = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.Windows),"explorer.exe");
        using var process = Process.Start(new ProcessStartInfo(explorer) {
            UseShellExecute = false, Arguments = "/select,\"" + path + "\""
        }) ?? throw new IOException();
    }
}
