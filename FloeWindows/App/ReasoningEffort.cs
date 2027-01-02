// SPDX-License-Identifier: MPL-2.0
using System.Diagnostics;
using System.Security.Cryptography;
using System.Text.Json;
using Avalonia.Automation;

namespace Floe.Windows;

// Only the local core knows which choices actually map to different provider requests.
internal sealed record EffortBinding(string Key, string Engine, long Length, long Modified)
{
    internal static string Host => Path.Combine(AppContext.BaseDirectory,"Core",
        OperatingSystem.IsWindows() ? "FloeCoreHost.exe" : "FloeCoreHost");

    internal static string ModelKey(ModelProfile model) => Convert.ToHexString(SHA256.HashData(
        JsonSerializer.SerializeToUtf8Bytes(new { model.Id, model.Provider, model.BaseUrl, model.Model })));

    internal static EffortBinding? Current(ModelProfile model)
    {
        try
        {
            var file = new FileInfo(Host);
            return file.Exists ? new(ModelKey(model), file.FullName, file.Length, file.LastWriteTimeUtc.Ticks) : null;
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException) { return null; }
    }

    internal static readonly string[] Levels = ["fast","low","medium","high","maximum"];

    internal async Task<string[]> Query(ModelProfile model)
    {
        try
        {
            if (Current(model) != this || !Uri.TryCreate(model.BaseUrl,UriKind.Absolute,out var uri) ||
                uri.UserInfo != "" || uri.Query != "" || uri.Fragment != "" ||
                uri.Scheme != "https" && !(uri.Scheme == "http" && uri.IsLoopback)) return [];
            var data = JsonSerializer.SerializeToUtf8Bytes(new { provider=model.Provider, baseUrl=model.BaseUrl, model=model.Model });
            if (data.Length > 8192) return [];
            using var process = new Process
            {
                StartInfo = new(Engine)
                {
                    WorkingDirectory = Path.GetDirectoryName(Engine)!,
                    UseShellExecute = false, CreateNoWindow = true,
                    StandardInputEncoding = new System.Text.UTF8Encoding(false),
                    RedirectStandardInput = true, RedirectStandardOutput = true, RedirectStandardError = true
                }
            };
            var start = process.StartInfo;
            start.ArgumentList.Add("--reasoning-options");
            start.Environment.Clear();
            if (OperatingSystem.IsWindows())
            {
                start.Environment["SystemRoot"] = Environment.GetEnvironmentVariable("SystemRoot");
                start.Environment["PATH"] = Environment.SystemDirectory;
            }
            start.Environment["TMPDIR"] = start.Environment["TEMP"] = start.Environment["TMP"] = Path.GetTempPath();
            if (!process.Start()) return [];
            using var timeout = new CancellationTokenSource(TimeSpan.FromSeconds(3));
            try
            {
                var token = timeout.Token;
                using var stop = token.Register(() =>
                {
                    try { if (!process.HasExited) process.Kill(); }
                    catch (Exception e) when (e is InvalidOperationException or System.ComponentModel.Win32Exception) { }
                });
                await process.StandardInput.BaseStream.WriteAsync(data, token);
                process.StandardInput.Close();
                var buffer = new byte[257];
                int n = await process.StandardOutput.BaseStream.ReadAtLeastAsync(buffer,buffer.Length,false,token);
                if (n == buffer.Length) return [];
                await process.WaitForExitAsync(token);
                if (process.ExitCode != 0 || Current(model) != this) return [];
                var options = JsonSerializer.Deserialize<string[]>(buffer.AsSpan(0,n));
                if (options != null && options.SequenceEqual(Levels.Where(options.Contains))) return options;
            }
            finally { if (!process.HasExited) process.Kill(); }
        }
        catch (Exception e) when (e is IOException or JsonException or OperationCanceledException or
            UnauthorizedAccessException or System.ComponentModel.Win32Exception or InvalidOperationException) { }
        return [];
    }
}

internal sealed record RunEffort(string Binding, string Mode, string Level)
{
    internal bool Matches(ModelProfile model, string mode) => Mode == mode && Binding == EffortBinding.ModelKey(model)
        && EffortBinding.Levels.Contains(Level) && (Level != "fast" || mode == "chat");
}

internal sealed partial class Store
{
    internal bool EffortOwner(string? owner)
    {
        if (owner == null) return true;
        if (!MaySaveDraft(owner)) return false;
        using var exists = Cmd("SELECT 1 FROM sqlite_master WHERE type='table' AND name='schedule_plans'");
        if (exists.ExecuteScalar() == null) return true;
        using var cmd = Cmd("SELECT 1 FROM schedule_plans WHERE owner=@p0", owner);
        return cmd.ExecuteScalar() == null;
    }

    // Chat follows the local conversation. Agent and Plan share a model preference.
    private static string EffortSlot(string? owner, string mode) => mode == "chat" ? owner ?? "home" : "model";
    internal string? EffortLevel(string? owner, string mode, string binding)
    {
        using var cmd = Cmd("SELECT level FROM composer_effort WHERE slot=@p0 AND binding=@p1",EffortSlot(owner,mode),binding);
        return cmd.ExecuteScalar() as string;
    }

    internal void ChooseEffort(string? owner, string mode, string binding, string? level)
    {
        if (!EffortOwner(owner) || mode is not ("agent" or "plan" or "chat") ||
            level != null && (!EffortBinding.Levels.Contains(level) || mode != "chat" && level == "fast"))
            throw new InvalidOperationException();
        var slot = EffortSlot(owner,mode);
        if (level == null)
            Exec("DELETE FROM composer_effort WHERE slot=@p0 AND binding=@p1",slot,binding);
        else
            Exec("INSERT OR REPLACE INTO composer_effort VALUES(@p0,@p1,@p2,@p3)",
                slot,binding,level,mode == "chat" ? owner : null);
    }

    // Runs and pending messages keep the admitted value even when the composer changes later.
    private void BindRunEffort(Conversation task, bool first, RunEffort? effort)
    {
        Exec("DELETE FROM run_effort WHERE owner=@p0",task.Id);
        if (effort == null) return;
        if (!EffortOwner(task.Id)) throw new InvalidOperationException();
        if (first && task.Mode == "chat")
        {
            ChooseEffort(task.Id,task.Mode,effort.Binding,effort.Level);
            ChooseEffort(null,task.Mode,effort.Binding,null);
        }
        Exec("INSERT INTO run_effort VALUES(@p0,@p1,@p2,@p3,@p4)",task.Id,task.Run,effort.Binding,effort.Mode,effort.Level);
    }

    internal RunEffort? PreviousEffort(Conversation task)
    {
        using var cmd = Cmd("SELECT binding,mode,level FROM run_effort WHERE owner=@p0 AND run=@p1",task.Id,task.Run);
        using var row = cmd.ExecuteReader();
        return row.Read() ? new(row.GetString(0),row.GetString(1),row.GetString(2)) : null;
    }

    internal RunEffort? PendingEffort(WaitingInput input)
    {
        using var cmd = Cmd("""
            SELECT e.binding,e.mode,e.level FROM pending_effort e JOIN pending_inputs p ON p.id=e.id
            WHERE p.owner=@p0 AND p.batch=@p1 AND p.id=@p2
            """,input.Owner,input.Batch,input.Id);
        using var row = cmd.ExecuteReader();
        return row.Read() ? new(row.GetString(0),row.GetString(1),row.GetString(2)) : null;
    }
}

internal sealed partial class Workbench
{
    private readonly SemaphoreSlim effortQueries = new(1);
    private EffortBinding? effortBinding;
    private Task<string[]>? effortQuery;
    private Button? effortButton;
    private int effortRevision;

    private string EffortTitle(string? level) => level switch
    {
        "fast" => T("快速","Fast"), "low" => T("低","Low"), "medium" => T("中","Medium"),
        "high" => T("高","High"), "maximum" => T("最高","Maximum"), _ => T("自动","Automatic")
    };

    private void AddReasoning(Panel options)
    {
        var button = ButtonOf("", () => Task.CompletedTask);
        button.IsVisible = false;
        AutomationProperties.SetAutomationId(button, "composer.reasoning");
        options.Children.Add(button);
        effortButton = button;
        _ = BindReasoning(button);
    }

    private async Task BindReasoning(Button button)
    {
        int revision = ++effortRevision;
        var editor = input;
        var owner = selected?.Id;
        var originalMode = mode;
        bool SameEditor() => revision == effortRevision && editor == input && selected?.Id == owner &&
            originalMode == mode && !closing && !Exiting && !updating;
        try
        {
            button.IsVisible = false;
            if (mode is not ("chat" or "agent" or "plan") || !db.EffortOwner(owner) ||
                prefs.Current() is not { } model || model.OmitReasoningParameters || EffortBinding.Current(model) is not { } binding) return;
            if (effortBinding != binding || effortQuery == null)
            {
                effortBinding = binding;
                effortQuery = Probe();

                async Task<string[]> Probe()
                {
                    await effortQueries.WaitAsync();
                    try
                    {
                        if (binding != effortBinding || closing || Exiting) return [];
                        return await Task.Run(() => binding.Query(model));
                    }
                    finally { effortQueries.Release(); }
                }
            }
            var options = (await effortQuery).Where(x => x != "fast" || originalMode == "chat").ToArray();
            if (options.Length == 0 || !SameEditor() || prefs.Current() != model ||
                EffortBinding.Current(model) != binding || !db.EffortOwner(owner)) return;
            var saved = db.EffortLevel(owner,mode,binding.Key);
            var level = saved != null && options.Contains(saved) ? saved : null;
            SetChip(button, "reasoning", EffortTitle(level), 126);
            Hint(button, T("思考强度","Reasoning effort") + " · " + EffortTitle(level));
            var run = selected?.Run;
            Menu(button, new string?[] { null }.Concat(options).Select(choice =>
            {
                var item = Item(EffortTitle(choice), () =>
                {
                    if (!SameEditor() || TemporaryChatActive || OnPage || preparing || app.Active != null ||
                        selected?.Run != run || prefs.Current() != model || EffortBinding.Current(model) != binding ||
                        db.EffortLevel(owner,mode,binding.Key) != saved) return Task.CompletedTask;
                    try { db.ChooseEffort(owner,mode,binding.Key,choice); }
                    catch (Exception e) when (e is Microsoft.Data.Sqlite.SqliteException or InvalidOperationException)
                    {
                        Notice(T("未能保存思考强度。","Couldn’t save the reasoning preference."), true);
                        return Task.CompletedTask;
                    }
                    _ = BindReasoning(button);
                    FocusComposer();
                    return Task.CompletedTask;
                });
                if (choice == level) item.Icon = Text("✓");
                return item;
            }).ToArray());
            button.IsEnabled = app.Active == null;
            button.IsVisible = true;
        }
        catch (Exception e) when (e is Microsoft.Data.Sqlite.SqliteException or InvalidOperationException or IOException)
        {
            if (SameEditor()) button.IsVisible = false;
        }
    }

    private RunEffort? ChosenEffort(string? owner, string taskMode, ModelProfile model)
    {
        if (model.OmitReasoningParameters || taskMode is not ("agent" or "chat" or "plan") || !db.EffortOwner(owner)) return null;
        string key = EffortBinding.ModelKey(model);
        if (db.EffortLevel(owner,taskMode,key) is not { } level) return null;
        if (effortQuery is { IsCompleted: false } && effortBinding?.Key == key)
            throw new InvalidOperationException(T("正在读取思考强度，请稍后发送。","Loading reasoning options. Try again shortly."));
        var choice = new RunEffort(key,taskMode,level);
        return effortBinding?.Key == key && EffortBinding.Current(model) == effortBinding &&
            effortQuery is { IsCompletedSuccessfully: true } && effortQuery.Result.Contains(level) &&
            choice.Matches(model,taskMode) ? choice : null;
    }
}
