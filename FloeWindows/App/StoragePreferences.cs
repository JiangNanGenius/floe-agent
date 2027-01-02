// SPDX-License-Identifier: MPL-2.0
using System.Diagnostics;
using Avalonia.Platform.Storage;

namespace Floe.Windows;

internal sealed record StorageUsage(long Database, long Tasks, long Creative, long Services, int Files, bool Partial)
{
    internal long Total => checked(Database + Tasks + Creative + Services);
    private const FileAttributes Unsafe = FileAttributes.ReparsePoint | FileAttributes.Offline | FileAttributes.Device;

    internal static string ValidateDirectory(string path)
    {
        if (!WorkspaceFolder.LocalName(path, out var local)) throw new IOException();
        for (var dir = new DirectoryInfo(local); dir != null; dir = dir.Parent)
            if ((dir.Attributes & (Unsafe | FileAttributes.Directory)) != FileAttributes.Directory)
                throw new IOException();
        return local;
    }

    // Count logical lengths only. Never follow workspace roots, links, or attachment references.
    internal static StorageUsage Measure(string directory, IReadOnlyList<string> projects, CancellationToken token)
    {
        token.ThrowIfCancellationRequested();
        string root = ValidateDirectory(directory);
        var excluded = new HashSet<string>(projects, WorkspaceFolder.Paths);
        for (var parent = new DirectoryInfo(root); parent != null; parent = parent.Parent)
            if (excluded.Contains(parent.FullName)) throw new IOException();
        bool partial = false;
        int entries = 0, files = 0;
        long Count(string name, bool folder)
        {
            var start = Path.Combine(root, name);
            long bytes = 0;
            void Visit(string path, int depth)
            {
                token.ThrowIfCancellationRequested();
                if (depth > 24 || ++entries > 100_000 || excluded.Contains(path)) { partial = true; return; }
                try
                {
                    var attrs = File.GetAttributes(path);
                    if ((attrs & Unsafe) != 0) { partial = true; return; }
                    bool isDirectory = (attrs & FileAttributes.Directory) != 0;
                    if (depth == 0 && folder != isDirectory) { partial = true; return; }
                    if (isDirectory)
                    {
                        ValidateDirectory(path);
                        foreach (string item in Directory.EnumerateFileSystemEntries(path))
                        {
                            Visit(item, depth + 1);
                            if (entries > 100_000) break;
                        }
                    }
                    else
                    {
                        bytes = checked(bytes + new FileInfo(path).Length);
                        files++;
                    }
                }
                catch (FileNotFoundException) when (depth == 0) { }
                catch (DirectoryNotFoundException) when (depth == 0) { }
                catch (Exception ex) when (ex is IOException or UnauthorizedAccessException) { partial = true; }
            }
            Visit(start, 0);
            return bytes;
        }
        checked
        {
            long database = Count("desktop.sqlite", false) + Count("desktop.sqlite-wal", false) +
                Count("desktop.sqlite-shm", false);
            long tasks = Count("Tasks", true) + Count("Delegation", true) + Count("Cache", true);
            long creative = Count("Creative", true);
            long services = Count("Extensions", true) + Count("DeviceLink", true) + Count("Timekeeping", true);
            return new(database, tasks, creative, services, files, partial);
        }
    }
}

internal sealed partial class Workbench
{
    private Control StoragePanel(Window owner, Action archived)
    {
        var sizes = Enumerable.Range(0, 5).Select(_ => Text("—")).ToArray();
        var message = Text("", 13);
        var status = Text("", 13);
        var root = db.DirectoryPath;
        CancellationTokenSource? scan = null;
        static string Size(long length)
        {
            double amount = length;
            int unit = 0;
            string[] units = ["B", "KiB", "MiB", "GiB", "TiB"];
            while (amount >= 1024 && unit < units.Length - 1) { amount /= 1024; unit++; }
            return $"{amount:0.##} {units[unit]}";
        }
        Button refresh = null!;
        async Task RefreshSize()
        {
            if (scan != null) return;
            using var current = new CancellationTokenSource();
            scan = current;
            refresh.IsEnabled = false;
            message.Text = T("正在统计…", "Calculating…");
            foreach (var value in sizes) value.Text = "—";
            try
            {
                var projects = WorkspaceRoots();
                var result = await Task.Run(() => StorageUsage.Measure(root, projects, current.Token), current.Token);
                if (current.IsCancellationRequested) return;
                long[] totals = [result.Total, result.Database, result.Tasks, result.Creative, result.Services];
                for (int i = 0; i < totals.Length; i++) sizes[i].Text = Size(totals[i]);
                message.Text = T($"{result.Files} 个文件", $"{result.Files} files") +
                    (result.Partial ? T(" · 部分项目已跳过", " · Some items skipped") : "");
            }
            catch (OperationCanceledException) when (current.IsCancellationRequested) { }
            catch (Exception ex) when (ex is not OutOfMemoryException)
            {
                if (!current.IsCancellationRequested) message.Text = T("统计失败，请重试。", "Could not calculate sizes. Try again.");
            }
            finally
            {
                if (scan == current) { scan = null; refresh.IsEnabled = true; }
            }
        }
        refresh = ButtonOf(T("刷新", "Refresh"), RefreshSize);
        var reveal = Do(T("显示位置", "Show folder"), () =>
        {
            try
            {
                var location = StorageUsage.ValidateDirectory(root);
                if (!OperatingSystem.IsWindows() || Program.Smoke) throw new IOException();
                var explorer = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.Windows), "explorer.exe");
                using var process = Process.Start(new ProcessStartInfo(explorer) { UseShellExecute = false, ArgumentList = { location } });
                if (process == null) throw new IOException();
                status.Text = "";
            }
            catch { status.Text = T("无法打开数据文件夹。", "Cannot open the data folder."); }
        });
        var open = Do(T("查看已归档", "View archive"), archived);
        open.IsEnabled = !TemporaryChatActive;
        Avalonia.Automation.AutomationProperties.SetAutomationId(open,"settings.archive");
        Avalonia.Automation.AutomationProperties.SetAutomationId(reveal,"settings.reveal");
        var location = Plain(root);
        var pending = Text("", 13);
        Button cancel = null!;
        cancel = Do(T("取消迁移","Cancel move"), () =>
        {
            if (Program.Smoke) return;
            try { Program.Storage.Request(null,[]); ShowPending(); }
            catch { status.Text = T("无法取消迁移。","Could not cancel the move."); }
        });
        void ShowPending()
        {
            var next = Program.Smoke ? null : Program.Storage.Pending;
            cancel.IsVisible = pending.IsVisible = next != null;
            pending.Text = T("退出并重新打开后迁移到 ","Move on next launch to ") + next;
        }
        var change = ButtonOf(T("更改工作目录","Change work folder"), async () =>
        {
            if (Program.Smoke || TemporaryChatActive || closing || Exiting) return;
            var folders = await owner.StorageProvider.OpenFolderPickerAsync(new() { AllowMultiple = false });
            if (!owner.IsVisible || folders.FirstOrDefault()?.TryGetLocalPath() is not { } parent) return;
            var target = Path.Combine(parent,"Floe Data");
            if (!await ConfirmIn(owner, T("下次启动时，将会话、附件、任务文件和缓存迁移到以下位置。验证后清理旧副本，项目原件留在原处。",
                "On next launch, move chats, saved attachments, task files and caches here. Old copies will be removed after verification. Project originals stay in place.") + "\n" + target, true) || !owner.IsVisible) return;
            try { Program.Storage.Request(target,WorkspaceRoots()); ShowPending(); status.Text = ""; }
            catch { status.Text = T("请选择其他本机位置，避开项目和已有的 Floe Data 文件夹。",
                "Choose a local location outside projects without an existing Floe Data folder."); }
        });
        Avalonia.Automation.AutomationProperties.SetAutomationId(change,"settings.workFolder");
        ShowPending();
        var panel = new StackPanel { Spacing = 12, Children = {
            Group(Text(T("工作目录","Work folder"),15,true),location,
                Caption(T("任务和依赖缓存分开存放。自选项目和外部附件留在原处。",
                    "Task files and dependency caches are separate. Projects and external attachments stay in place.")),
                pending, new WrapPanel { Children = { change, cancel } }),
            Group(Field(T("应用数据", "App data"), sizes[0]),
                Field(T("会话与设置", "Chats and settings"), sizes[1]),
                Field(T("任务、缓存与撤销记录", "Tasks, caches and undo history"), sizes[2]),
                Field(T("创意", "Creative"), sizes[3]),
                Field(T("设备与扩展", "Devices and extensions"), sizes[4])),
            message, new WrapPanel { Children = { refresh, reveal, open } }, status, LocalDiagnostics(owner)
        }};
        panel.AttachedToVisualTree += async (_, _) => await RefreshSize();
        void CancelScan() { scan?.Cancel(); scan = null; }
        panel.DetachedFromVisualTree += (_, _) => CancelScan();
        owner.Closed += (_, _) => CancelScan();
        return panel;
    }
}
