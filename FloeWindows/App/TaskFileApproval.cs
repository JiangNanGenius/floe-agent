// SPDX-License-Identifier: MPL-2.0
using Avalonia.Automation;
using System.Text.Json.Nodes;
using Floe.Windows.Host;

namespace Floe.Windows;

internal enum FilePolicy { Model = 0, Ask = 1, FullAccess = 2 }

internal sealed partial class Store
{
    // Only the desktop can change the policy for an already authorized project.
    private static string ReviewSlot(string? owner, string root)
    {
        if (owner != null) return owner;
        string path = Path.TrimEndingDirectorySeparator(root);
        return "new/" + (OperatingSystem.IsWindows() ? path.ToUpperInvariant() : path);
    }

    internal bool? FileReviewChoice(string? owner, string root) =>
        ReviewPolicy(owner,root) is { } value ? value != FilePolicy.FullAccess : null;

    internal FilePolicy? ReviewPolicy(string? owner, string root)
    {
        if (root.Length == 0) return null;
        if (owner != null)
        {
            using var saved = Cmd("SELECT root FROM threads WHERE id=@p0", owner);
            if (saved.ExecuteScalar() is not string path || !WorkspaceFolder.Paths.Equals(root, path) ||
                !MaySaveDraft(owner)) return null;
        }
        var slot = ReviewSlot(owner,root);
        bool Has(string key)
        {
            using var cmd = Cmd("SELECT 1 FROM file_reviews WHERE slot=@p0", key);
            return cmd.ExecuteScalar() != null;
        }
        if (Has(slot)) return FilePolicy.Ask;
        if (Has("full/"+slot)) return FilePolicy.FullAccess;
        if (owner != null || Has("model/"+slot)) return FilePolicy.Model;
        var fallback = Load().DefaultFilePolicy;
        return Enum.IsDefined(fallback) ? fallback : FilePolicy.Ask;
    }

    internal void ChooseFileReview(string? owner, string root, bool ask) =>
        ChoosePolicy(owner,root,ask ? FilePolicy.Ask : FilePolicy.Model);

    private void ClearReview(string slot) =>
        Exec("DELETE FROM file_reviews WHERE slot IN (@p0,@p1,@p2)",slot,"model/"+slot,"full/"+slot);

    internal void ChoosePolicy(string? owner, string root, FilePolicy policy)
    {
        if (!Enum.IsDefined(policy) || ReviewPolicy(owner, root) == null) throw new InvalidOperationException();
        var slot = ReviewSlot(owner, root);
        Exec("SAVEPOINT file_policy");
        try
        {
            ClearReview(slot);
            if (policy == FilePolicy.Ask)
                Exec("INSERT INTO file_reviews VALUES(@p0,@p1)", slot, owner);
            if (policy == FilePolicy.Model)
                Exec("INSERT INTO file_reviews VALUES(@p0,@p1)", "model/"+slot, owner);
            if (policy == FilePolicy.FullAccess)
                Exec("INSERT INTO file_reviews VALUES(@p0,@p1)", "full/"+slot, owner);
            Exec("RELEASE file_policy");
        }
        catch
        {
            Exec("ROLLBACK TO file_policy");
            Exec("RELEASE file_policy");
            throw;
        }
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
    private void AddFilePolicy(Panel options)
    {
        filePolicy = null;
        if (mode is not ("agent" or "goal") || project.Length == 0 || TemporaryChatActive) return;
        var owner = selected?.Id;
        var root = project;
        var editor = input;
        FilePolicy? ask;
        try { ask = db.ReviewPolicy(owner, root); }
        catch (Microsoft.Data.Sqlite.SqliteException) { Notice(T("无法读取文件审批设置。", "Could not read file review settings."), true); return; }
        if (ask == null) return;
        var choice = ButtonOf("", () => Task.CompletedTask);
        void Update(FilePolicy review)
        {
            var label = review switch
            {
                FilePolicy.Ask => T("询问","Ask"),
                FilePolicy.Model => T("自动审批","Auto approval"),
                _ => T("完全访问","Full access")
            };
            SetChip(choice, "review", label, 122);
            Hint(choice, T("项目文件变更", "Project file changes") + " · " + label);
        }
        Update(ask.Value);
        filePolicy = choice;
        AutomationProperties.SetAutomationId(choice, "composer.fileReview");
        async Task Change(FilePolicy value)
        {
            if (editor != input || owner != selected?.Id || root != project || mode is not ("agent" or "goal") || OnPage ||
                TemporaryChatActive || Exiting || closing || updating || preparing || app.Active != null ||
                choice != filePolicy) return;
            if (value==FilePolicy.FullAccess && !await ConfirmFullAccess(this,false)) return;
            if (choice != filePolicy || editor != input || owner != selected?.Id || root != project ||
                TemporaryChatActive || OnPage || closing || Exiting || updating || preparing || app.Active != null) return;
            try
            {
                db.ChoosePolicy(owner, root, value);
                Update(value);
                RefreshFailedPrompt();
                FocusComposer();
            }
            catch (Microsoft.Data.Sqlite.SqliteException)
            { Notice(T("未能保存文件审批设置。", "Could not save file review settings."), true); }
        }
        options.Children.Insert(4, Menu(choice,
            Item(T("询问", "Ask"), () => Change(FilePolicy.Ask)),
            Item(T("自动审批", "Auto approval"), () => Change(FilePolicy.Model)),
            Item(T("完全访问", "Full access"), () => Change(FilePolicy.FullAccess))));
    }
}

internal sealed partial class Runtime
{
    private async Task<bool> ReviewLocalFile(string name, JsonObject args, string root, long stamp, CancellationToken token, Conversation? automatic, string instruction)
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
        if (automatic != null && file != null)
        {
            var result = await AutoReview(automatic,file,args.ToJsonString(),a.OptionalString("expectedSHA256"),instruction,stamp,token);
            if (result.HasValue) return result.Value;
            title = T("需要你确认文件变更","Manual file review required");
        }
        if (await Ask(title, detail, false, token, file, localOnly: true) != "allow") return false;
        token.ThrowIfCancellationRequested();
        return stamp == ProjectGrant.RootStamp(root);
    }
}
