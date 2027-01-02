// SPDX-License-Identifier: MPL-2.0
using System.Text.Json;
using Avalonia.Threading;
using Floe.Windows.Host;

namespace Floe.Windows;

internal sealed partial class Runtime
{
    private async Task<bool> CommandClear(string text, CancellationToken token)
    {
        using var timeout = CancellationTokenSource.CreateLinkedTokenSource(token);
        timeout.CancelAfter(TimeSpan.FromSeconds(5));
        try
        {
            var result = await ApprovalReviewer.Query(text,Db.DirectoryPath,timeout.Token);
            token.ThrowIfCancellationRequested();
            if (result=="clear") return true;
            if (result=="stopped")
            {
                Activity(T("已拦截可能造成严重破坏的命令。","Blocked a potentially destructive command."));
                return false;
            }
        }
        catch (Exception e) when (e is not OutOfMemoryException) { token.ThrowIfCancellationRequested(); }
        Activity(T("安全检查不可用，命令未执行。","Safety check unavailable. Command was not run."));
        return false;
    }

    private async Task<bool> ReviewShell(Conversation owner, ShellTools.ShellRequest request,
        FilePolicy? policy, long stamp, string instruction, string secret, CancellationToken token)
    {
        if (!Dispatcher.UIThread.CheckAccess())
            return await Dispatcher.UIThread.InvokeAsync(() => ReviewShell(owner,request,policy,stamp,instruction,secret,token));
        bool Current() => ReferenceEquals(Active,owner) && !Stopping && !token.IsCancellationRequested &&
            (policy==null || stamp==ProjectGrant.RootStamp(owner.Root) && Db.ReviewPolicy(owner.Id,owner.Root)==policy);
        // Evaluate the original command, including unescaped piped input. Never
        // derive authority from a display string, tool argument or model output.
        var check = request.Command + (request.Stdin==null ? "" : "\n"+request.Stdin) +
            (request.Environment.Count==0 ? "" : "\n"+string.Join("\n",request.Environment.Values));
        if (!Current() || !await CommandClear(check,token) || !Current()) return false;
        if (policy==FilePolicy.FullAccess) return true;
        if (policy==FilePolicy.Model && request.Stdin==null && request.Environment.Count==0)
        {
            if (RoutineCommand(request.Host,request.Command)) return true;
            var model = Settings.Models.SingleOrDefault(m=>m.Enabled && m.Id==Settings.ApprovalModel);
            if (model!=null && instruction.Length is >0 and <=4096 && request.Command.Length<=8192 &&
                !Workbench.SensitiveTaskText(instruction) && !Workbench.SensitiveTaskText(request.ApprovalText) &&
                (secret.Length==0 || !instruction.Contains(secret,StringComparison.Ordinal) &&
                    !request.ApprovalText.Contains(secret,StringComparison.Ordinal)))
            {
                string result;
                using var timeout = CancellationTokenSource.CreateLinkedTokenSource(token);
                timeout.CancelAfter(TimeSpan.FromSeconds(Settings.ApprovalThinking ? 40 : 23));
                try
                {
                    var arguments = JsonSerializer.Serialize(new {
                        host=request.Host, command=request.Command, cwd=request.DisplayCwd, background=request.Background,
                        administrator=WindowsAccess.IsAdministrator()
                    });
                    result = await ApprovalReviewer.Query(new {
                        mode="automatic", tool="exec.shell", arguments, target=request.DisplayCwd, instruction,
                        provider=model.Provider, baseUrl=model.BaseUrl, model=model.Model,
                        key=Db.Key(model.Id), thinking=Settings.ApprovalThinking,
                        omitReasoningParameters=model.OmitReasoningParameters
                    },Db.DirectoryPath,timeout.Token);
                }
                catch (Exception e) when (e is not OutOfMemoryException)
                {
                    token.ThrowIfCancellationRequested();
                    result="ask";
                }
                if (!Current() || result=="stopped") return false;
                if (Settings.ApprovalModel==model.Id && Settings.Models.Contains(model) && result is "allow" or "deny")
                {
                    Activity(result=="allow" ? T("模型已允许本次命令。","Reviewer allowed this command.") :
                        T("模型已拒绝本次命令。","Reviewer denied this command."));
                    return result=="allow";
                }
            }
        }
        return Current() && await Ask("high",request.ApprovalText,false,token,localOnly:true)=="allow" && Current();
    }

    internal static bool RoutineCommand(string host,string command) =>
        (host,command.Trim(' ','\t').ToLowerInvariant()) is
            ("cmd","ver" or "cd") or ("powershell","get-location" or "get-date" or "get-host");
}
