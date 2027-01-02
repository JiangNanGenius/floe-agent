// SPDX-License-Identifier: MPL-2.0
using System.Text.Json;
using System.Diagnostics;
using Floe.Windows.Host;

namespace Floe.Windows;

// Only the caller's already-authorized local file operations reach this reviewer.
// No tools, prior messages, attachment references, or absolute workspace paths.
internal static class ApprovalReviewer
{
    internal static bool Eligible(string root, FileReview file, string? expected, string instruction)
    {
        if (instruction.Length is 0 or > 4096 || file.Preview.Length > 12000 ||
            file.Path.Length is 0 or > 512 || file.Overwrite ||
            file.Path.Split('/', '\\').Any(part => part.Length == 0 || part.StartsWith('.')) ||
            file.Path.Any(char.IsControl) || Path.GetExtension(file.Path).ToLowerInvariant() is not (".txt" or ".md") ||
            Workbench.SensitiveTaskText(file.Path) || Workbench.SensitiveTaskText(file.Preview) ||
            Workbench.SensitiveTaskText(instruction)) return false;
        var path = new WorkspaceGuard(root).Resolve(file.Path,true);
        if (file.Tool == "workspace.createFile") return !Path.Exists(path);
        return file.Tool is "workspace.writeFile" or "workspace.applyPatch" &&
            expected is { Length: 64 } && expected.All(Uri.IsHexDigit) && File.Exists(path);
    }

    internal static async Task<string> Query(object request, string directory, CancellationToken token)
    {
        byte[] data = JsonSerializer.SerializeToUtf8Bytes(request);
        if (data.Length > 131072) return "ask";
        var start = new ProcessStartInfo(EffortBinding.Host)
        {
            WorkingDirectory = Path.GetDirectoryName(EffortBinding.Host)!,
            UseShellExecute = false, CreateNoWindow = true,
            RedirectStandardInput = true, RedirectStandardOutput = true
        };
        start.ArgumentList.Add("--approval");
        TaskEnvironment.Apply(start,directory);
        using var process = Process.Start(start) ?? throw new IOException();
        try
        {
            await process.StandardInput.BaseStream.WriteAsync(data,token);
            process.StandardInput.Close();
            var buffer = new byte[64];
            int n = await process.StandardOutput.BaseStream.ReadAtLeastAsync(buffer,buffer.Length,false,token);
            if (n==buffer.Length) return "ask";
            await process.WaitForExitAsync(token);
            return process.ExitCode == 0 ? System.Text.Encoding.UTF8.GetString(buffer,0,n).Trim() : "ask";
        }
        finally
        {
            System.Security.Cryptography.CryptographicOperations.ZeroMemory(data);
            if (!process.HasExited) process.Kill();
        }
    }
}

internal sealed partial class Runtime
{
    private async Task<bool?> AutoReview(Conversation task, FileReview file, string arguments, string? expected,
        string instruction, long stamp, CancellationToken token)
    {
        try
        {
            var id = Settings.ApprovalModel;
            var model = Settings.Models.SingleOrDefault(m=>m.Enabled && m.Id==id);
            if (!ReferenceEquals(Active,task) || !Db.MaySaveDraft(task.Id) ||
                Db.ReviewPolicy(task.Id,task.Root) != FilePolicy.Model ||
                stamp != ProjectGrant.RootStamp(task.Root) ||
                !ApprovalReviewer.Eligible(task.Root,file,expected,instruction)) return null;
            using var timeout = CancellationTokenSource.CreateLinkedTokenSource(token);
            timeout.CancelAfter(TimeSpan.FromSeconds(Settings.ApprovalThinking ? 40 : 23));
            var target = new WorkspaceGuard(task.Root).Resolve(file.Path,true);
            var result = await ApprovalReviewer.Query(new {
                mode="automatic", tool=file.Tool, arguments, target, instruction,
                provider=model?.Provider, baseUrl=model?.BaseUrl, model=model?.Model,
                key=model==null ? null : Db.Key(model.Id), thinking=Settings.ApprovalThinking,
                omitReasoningParameters=model?.OmitReasoningParameters
            },Db.DirectoryPath,timeout.Token);
            token.ThrowIfCancellationRequested();
            if (!ReferenceEquals(Active,task) || Settings.ApprovalModel != id ||
                (model != null && !Settings.Models.Contains(model)) || stamp != ProjectGrant.RootStamp(task.Root) ||
                Db.ReviewPolicy(task.Id,task.Root) != FilePolicy.Model ||
                !WorkspaceFolder.Paths.Equals(target,new WorkspaceGuard(task.Root).Resolve(file.Path,true))) return null;
            if (result=="routine") return true;
            if (model == null || result is not ("allow" or "deny")) return null;
            Activity(result=="allow" ? T("模型已允许本次变更。","Model allowed this change.") :
                T("模型已拒绝本次变更。","Model declined this change."));
            return result=="allow";
        }
        catch (Exception e) when (e is not OutOfMemoryException)
        {
            token.ThrowIfCancellationRequested();
            return null;
        }
    }
}
