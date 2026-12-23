// SPDX-License-Identifier: MPL-2.0
using Avalonia.Automation;
using System.Text.Json.Nodes;
using Floe.Windows.Host;

namespace Floe.Windows;

internal sealed partial class Store
{
    // The only stored choice is a stricter review requirement. This table cannot grant access.
    private static string ReviewSlot(string? owner, string root)
    {
        if (owner != null) return owner;
        string path = Path.TrimEndingDirectorySeparator(root);
        return "new/" + (OperatingSystem.IsWindows() ? path.ToUpperInvariant() : path);
    }

    internal bool? FileReviewChoice(string? owner, string root)
    {
        if (root.Length == 0) return null;
        if (owner != null)
        {
            using var saved = Cmd("SELECT root FROM threads WHERE id=@p0", owner);
            if (saved.ExecuteScalar() is not string path || !WorkspaceFolder.Paths.Equals(root, path) ||
                !MaySaveDraft(owner)) return null;
        }
        using var cmd = Cmd("SELECT 1 FROM file_reviews WHERE slot=@p0", ReviewSlot(owner, root));
        return cmd.ExecuteScalar() != null;
    }

    internal void ChooseFileReview(string? owner, string root, bool ask)
    {
        if (FileReviewChoice(owner, root) == null) throw new InvalidOperationException();
        var slot = ReviewSlot(owner, root);
        if (ask) Exec("INSERT OR IGNORE INTO file_reviews VALUES(@p0,@p1)", slot, owner);
        else Exec("DELETE FROM file_reviews WHERE slot=@p0", slot);
    }

    // Called in the same transaction as the first user message. A schedule already has an owner.
    private bool IsNewReviewOwner(Conversation t)
    {
        using var exists = Cmd("SELECT 1 FROM threads WHERE id=@p0", t.Id);
        return exists.ExecuteScalar() == null;
    }
}

internal sealed partial class Workbench
{
    private Button? filePolicy;
    private void AddFilePolicy(StackPanel options)
    {
        filePolicy = null;
        if (mode is not ("agent" or "goal") || project.Length == 0 || TemporaryChatActive) return;
        var owner = selected?.Id;
        var root = project;
        var editor = input;
        bool? ask;
        try { ask = db.FileReviewChoice(owner, root); }
        catch (Microsoft.Data.Sqlite.SqliteException) { Notice(T("无法读取文件审批设置。", "Could not read file review settings."), true); return; }
        if (ask == null) return;
        var choice = ButtonOf("", () => Task.CompletedTask);
        void Update(bool review)
        {
            var label = review ? T("询问", "Ask") : T("自动", "Auto");
            SetChip(choice, "review", label, 88);
            Hint(choice, T("项目文件变更", "Project file changes") + " · " + label);
        }
        Update(ask.Value);
        filePolicy = choice;
        AutomationProperties.SetAutomationId(choice, "composer.fileReview");
        Task Change(bool value)
        {
            if (editor != input || owner != selected?.Id || root != project || mode is not ("agent" or "goal") || OnPage ||
                TemporaryChatActive || Exiting || closing || updating || preparing || app.Active != null ||
                choice != filePolicy) return Task.CompletedTask;
            try
            {
                db.ChooseFileReview(owner, root, value);
                Update(value);
                RefreshFailedPrompt();
                FocusComposer();
            }
            catch (Microsoft.Data.Sqlite.SqliteException)
            { Notice(T("未能保存文件审批设置。", "Could not save file review settings."), true); }
            return Task.CompletedTask;
        }
        options.Children.Insert(3, Menu(choice,
            Item(T("自动处理项目文件变更", "Apply project file changes automatically"), () => Change(false)),
            Item(T("更改项目文件前询问", "Ask before changing project files"), () => Change(true))));
    }
}

internal sealed partial class Runtime
{
    private async Task<bool> ReviewLocalFile(string name, JsonObject args, string root, long stamp, CancellationToken token)
    {
        var a = new JsonArgs(args);
        if (name == "jobs.submit" && a.RequiredString("tool") == "network.download")
        {
            name = "network.download";
            a = new JsonArgs(JsonNode.Parse(a.RequiredString("arguments"))!.AsObject());
        }
        if (name is not ("workspace.createFile" or "workspace.writeFile" or "workspace.applyPatch" or
            "workspace.undo" or "network.download")) return true;
        FileReview? file = null;
        string title, detail;
        if (name == "workspace.undo")
        {
            title = T("撤销项目文件变更", "Undo project file changes");
            int count = Math.Clamp(a.OptionalInt("steps") ?? 1, 1, 32);
            detail = (a.OptionalString("path") ?? T("所有项目文件", "All project files")) +
                "\n" + T($"最多撤销 {count} 步", $"Undo up to {count} changes");
        }
        else if (name == "network.download")
        {
            title = a.OptionalBool("overwrite") ? T("下载并允许覆盖文件", "Download and allow replacement") :
                T("下载到项目", "Download to project");
            var uri = new Uri(a.RequiredString("url"), UriKind.Absolute);
            detail = T("来源  ", "Source  ") + uri.GetComponents(UriComponents.SchemeAndServer, UriFormat.UriEscaped) +
                "\n" + T("目标路径  ", "Target path  ") + a.RequiredString("destination");
        }
        else
        {
            title = T("更改项目文件", "Change project file");
            detail = name + "\n" + args.ToJsonString();
            file = new FileReview(name, a.RequiredString("path"),
                a.RequiredString(name == "workspace.applyPatch" ? "patch" : "content"),
                name == "workspace.createFile" && a.OptionalBool("overwrite"));
        }
        if (await Ask(title, detail, false, token, file, localOnly: true) != "allow") return false;
        token.ThrowIfCancellationRequested();
        return stamp == ProjectGrant.RootStamp(root);
    }
}
