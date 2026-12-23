// SPDX-License-Identifier: MPL-2.0
using Avalonia.Platform.Storage;
using System.Text;

namespace Floe.Windows;

internal sealed partial class Workbench
{
    private enum ExportKind { Full, Text, Markdown }
    private async Task ChooseExport()
    {
        if (TemporaryChatActive || selected is not { } task || closing || Exiting || app.Active!=null) return;
        bool Current() => !TemporaryChatActive && !closing && !Exiting && selected==task && app.Active==null;
        var panel = new StackPanel { Spacing=8 };
        var form = Dialog(T("导出会话","Export conversation"),panel,440,320);
        panel.Children.Add(Single(task.Title,16,true));
        void Choice(string text,ExportKind kind) =>
            panel.Children.Add(Do(text,()=>form.Close(kind)));
        Choice(T("完整会话（含工具活动）","Conversation with tool activity"),ExportKind.Full);
        Choice(T("纯文本","Plain text"),ExportKind.Text);
        Choice("Markdown",ExportKind.Markdown);
        panel.Children.Add(Do(T("取消","Cancel"),()=>form.Close(null)));
        form.KeyDown+=(_,e)=>{ if (e.Key==Avalonia.Input.Key.Escape) { e.Handled=true; form.Close(null); } };
        var chosen = await form.ShowDialog<ExportKind?>(this);
        if (chosen is not { } kind || !Current()) return;
        string extension = kind==ExportKind.Markdown ? ".md" : ".txt";
        string? staging=null;
        try
        {
            string? path;
            string name = "Floe-"+kind+extension;
            if (Program.Smoke && Environment.GetEnvironmentVariable("FLOE_TEST_DESKTOP") != null)
                path=Path.Combine(db.DirectoryPath,name);
            else
            {
                var picked=await StorageProvider.SaveFilePickerAsync(new()
                {
                    SuggestedFileName=name,DefaultExtension=extension[1..],ShowOverwritePrompt=false,
                    FileTypeChoices=[new FilePickerFileType(extension[1..].ToUpperInvariant()) { Patterns=["*"+extension] }]
                });
                if (picked==null || !Current()) return;
                path=picked.TryGetLocalPath();
            }
            if (path==null || !Path.IsPathFullyQualified(path) || path.StartsWith(@"\\") || path.StartsWith("//") ||
                OperatingSystem.IsWindows() && (new DriveInfo(Path.GetPathRoot(path)!).DriveType==DriveType.Network ||
                    path.AsSpan(2).Contains(':')) ||
                !extension.Equals(Path.GetExtension(path),StringComparison.OrdinalIgnoreCase)) throw new IOException();
            var dest=new FileInfo(path);
            for (var dir=dest.Directory;dir!=null;dir=dir.Parent)
                if ((dir.Attributes & FileAttributes.ReparsePoint)!=0) throw new IOException();
            if (dest.Exists) throw new IOException();
            string temp=Path.Combine(dest.DirectoryName!,".floe-"+Guid.NewGuid().ToString("N")+".tmp");
            var bytes = ExportBytes(task,kind);
            await using (var file=new FileStream(temp,FileMode.CreateNew,FileAccess.Write,FileShare.None,65536,true))
            {
                staging=temp;
                await file.WriteAsync(bytes);
                await file.FlushAsync();
            }
            if (!Current()) return;
            File.Move(temp,path,false);
            staging=null;
            Notice(T("会话已导出。","Conversation exported."));
        }
        catch { if (Current()) Notice(T("导出失败，请选择新的本地文件名。","Export failed. Choose a new local file name."),true); }
        finally
        {
            if (staging!=null) try { File.Delete(staging); } catch (IOException) { } catch (UnauthorizedAccessException) { }
        }
    }

    private byte[] ExportBytes(Conversation task,ExportKind kind)
    {
        // Use the transcript projection. Never include raw images, hidden
        // attachment bytes, an unsent draft, tool arguments or connection data.
        var text = new StringBuilder();
        bool markdown=kind==ExportKind.Markdown;
        void Section(string name,string value)
        {
            string safe = TranscriptText(value).ReplaceLineEndings("\n");
            if (markdown)
            {
                text.Append("## ").AppendLine(name).AppendLine();
                // Treat untrusted text as literal content, including HTML and remote images.
                text.Append("    ").AppendLine(safe.Replace("\n","\n    ")).AppendLine();
            }
            else text.AppendLine(name).AppendLine(safe).AppendLine();
            if (text.Length>16*1024*1024) throw new InvalidDataException();
        }
        Section(T("会话","Conversation"),task.Title);
        foreach (var entry in db.DisplayHistory(task.Id))
        {
            switch (entry.Role)
            {
                case "user": Section(T("用户","User"),entry.Content); break;
                case "assistant": Section("Floe",entry.Content); break;
                case "activity" when kind==ExportKind.Full:
                    Section(T("工具","Tool"),app.ToolLabel(entry.Content.Split(" · ",2)[0])); break;
                case "checklist" when kind==ExportKind.Full:
                    var checklist=System.Text.Json.Nodes.JsonNode.Parse(entry.Content);
                    if (checklist?["steps"] is System.Text.Json.Nodes.JsonArray steps)
                        Section(T("清单","Checklist"),string.Join("\n",steps.Select(x=>x?["title"]?.ToString())));
                    break;
                case "error" when kind==ExportKind.Full: Section(T("状态","Status"),T("执行失败","Failed")); break;
            }
        }
        return Encoding.UTF8.GetBytes(text.ToString());
    }
}
