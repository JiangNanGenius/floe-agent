// SPDX-License-Identifier: MPL-2.0
#if DEBUG
using Avalonia.Automation;
using Avalonia.Interactivity;
using Avalonia.LogicalTree;
using Microsoft.Data.Sqlite;

namespace Floe.Windows;

internal sealed partial class Workbench
{
    private async Task CheckHistoryAttachments(int port, Action<string, Window?> capture)
    {
        if (!Program.Smoke || ShowActivated || app.Link != null || app.Active != null) throw new InvalidOperationException();
        bool reopen = Environment.GetEnvironmentVariable("FLOE_HISTORY_REOPEN") == "1";
        prefs.Chinese = !reopen;
        prefs.Notifications = false;
        prefs.Models.Add(new("fixture","Studio",$"http://127.0.0.1:{port}/v1","fixture","chat",Vision:true));
        prefs.Selected = "fixture";
        if (OperatingSystem.IsMacOS()) SystemDecorations = Avalonia.Controls.SystemDecorations.None;
        Width = reopen ? 740 : 1150;
        Height = 978;
        string root = Directory.CreateDirectory(Path.Combine(db.DirectoryPath,"A","Studio")).FullName;
        string other = Directory.CreateDirectory(Path.Combine(db.DirectoryPath,"B","Studio")).FullName;
        string folder = Directory.CreateDirectory(Path.Combine(root,"private-subdirectory")).FullName;
        string path = Path.Combine(folder,"report.txt"), image = Path.Combine(root,"photo.png");
        string outside = Path.Combine(other,"other.txt");
        const string sample = "attachment-snapshot";
        string prefix = reopen ? "en-compact-" : "zh-wide-";
        void Check(bool ok, string label)
        {
            if (!ok) throw new InvalidDataException(label);
            File.AppendAllText(Path.Combine(db.DirectoryPath,"history.log"),"PASS " + label + "\n");
        }
        async Task Wait(string label, Func<bool> ready)
        {
            for (int i=0; !ready(); i++)
            {
                if (i>300) throw new TimeoutException(label);
                await Task.Delay(25);
            }
            await Task.Delay(160);
        }
        Button Chip(long id, int index) => transcript.GetLogicalDescendants().OfType<Button>()
            .Single(b => AutomationProperties.GetAutomationId(b) == $"history.attachment.{id}.{index}");
        async Task<Window> Open(long id, int index, string expected, string shot)
        {
            await PressDesktopButton(Chip(id,index));
            await Wait(shot, () => OwnedWindows.SingleOrDefault() is Window w &&
                (expected == "image" ? w.GetLogicalDescendants().OfType<Image>().Any(i=>i.Source!=null)
                : w.GetLogicalDescendants().OfType<TextBlock>().Any(t=>t.Text?.Contains(expected)==true)));
            var window = OwnedWindows.Single();
            Check(!window.ShowActivated && window.GetLogicalDescendants().OfType<Button>().Count()==1 &&
                !window.GetLogicalDescendants().OfType<TextBox>().Any(),prefix + shot + " read only");
            capture(prefix + shot, window);
            return window;
        }
        async Task Done(Window window)
        {
            await PressDesktopButton(window.GetLogicalDescendants().OfType<Button>().Single());
            await Wait("dismiss",()=>!window.IsVisible);
        }
        LayoutApp();
        await Task.Delay(250);
        if (!reopen)
        {
            File.WriteAllText(path,sample);
            File.WriteAllText(outside,"outside");
            File.WriteAllText(Path.Combine(other,"report.txt"),"unrelated");
            File.WriteAllText(Path.Combine(root,"other.txt"),"wrong original");
            Mark.Value.Save(image);
            Select(null,root);
            mode = "agent";
            input.Text = "Review these files";
            await AddPickedFiles([path,image,outside]);
            await PressDesktopButton(send);
            await Wait("real local completion",()=>selected!=null && app.Active==null &&
                db.DisplayHistory(selected.Id).Any(m=>m.Content=="Attachments received."));
            input.Text = "keep this";
            input.SelectionStart = 0;
            input.SelectionEnd = 4;
        }
        var task = selected!;
        var summary = db.DisplayHistory(task.Id).First().Attachments!;
        var seq = db.TranscriptBounds(task.Id).First;
        Check(task.Root==root && input.SelectedText=="keep" && FlushDraft(),prefix + "owner and draft");
        Check(!db.DisplayHistory(task.Id).First().Content.Contains(sample) && summary.Names.Length==3 &&
            db.MessageFile(task,seq,summary,0)!=null && db.MessageFile(task,seq,summary,2)==null,
            prefix + "no body extraction or basename fallback");
        capture(prefix + "message",this);
        var offset = scroll.Offset;
        await Done(await Open(seq,0,sample,"text"));
        Check(scroll.Offset==offset && selected==task && input.Text=="keep this" && input.SelectedText=="keep",
            prefix + "reading position and selection intact");
        await Done(await Open(seq,1,"image","image"));
        await Done(await Open(seq,2,T("未保留","No verified"),"outside"));
        if (reopen)
        {
            var saved = File.GetLastWriteTimeUtc(path);
            File.WriteAllText(path,sample.ToUpperInvariant());
            File.SetLastWriteTimeUtc(path,saved);
            await Done(await Open(seq,0,"Original changed","changed"));
            File.Move(path,path+".prior");
            await Done(await Open(seq,0,"Original moved","missing"));
            var modal = await Open(seq,1,"image","before-revoke");
            Directory.Move(root,root+".prior");
            Directory.CreateDirectory(root);
            File.Copy(Path.Combine(root+".prior","photo.png"),image);
            await Wait("loss of scope",()=>!modal.IsVisible);
            Check(db.MessageFile(task,seq,summary,1)==null && input.Text=="keep this","replaced root closes preview");
            await Done(await Open(seq,1,"project changed","root"));
            return;
        }
        for (int i=0; i<3; ++i)
        {
            Chip(seq,i % 2).RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
            var opened = OwnedWindows.Single();
            opened.Close();
            await Task.Delay(200);
            Check(!OwnedWindows.Any() && opened.Content is Grid panel &&
                panel.Children.OfType<ContentControl>().Single(x=>x is not Button).Content==null,
                $"immediate close {i+1}, no late content");
        }
        var candidate = db.MessageFile(task,seq,summary,0)!;
        var waiting = new WaitingInput(task.Id,Store.Uuid(),Store.Uuid(),"queued",true);
        db.QueueInput(waiting,new("user","test",Attachments:summary) { LocalFiles=[candidate,null,null] });
        Check(db.WaitingMessage(waiting)?.LocalFiles?[0]==candidate && db.RemoveWaiting(waiting),
            "queued reference retained separately and cancelled");
        var old = Chip(seq,0);
        var next = db.New("Review these files",other,"agent");
        Select(next,other);
        old.RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
        Check(!OwnedWindows.Any() && db.MessageFile(next,seq,summary,0)==null,"stale click and same-name other project");
        db.Append(next.Id,new("user","hidden",Attachments:new("Old",["report.txt"])));
        db.Append(next.Id,new("user","hidden",Attachments:new("Two",["same.txt","SAME.txt"])));
        ReadHistory();
        await Task.Delay(250);
        var bounds = db.TranscriptBounds(next.Id);
        await Done(await Open(bounds.First,0,"未保留","legacy"));
        await Done(await Open(bounds.Last,1,"同名","duplicate"));
        using (var connection = new SqliteConnection(new SqliteConnectionStringBuilder
            { DataSource = Path.Combine(db.DirectoryPath,"desktop.sqlite"), Pooling = false }.ToString()))
        {
            connection.Open();
            void Set(string sql)
            {
                using var cmd = connection.CreateCommand();
                cmd.CommandText = sql;
                cmd.Parameters.AddWithValue("@owner", next.Id);
                cmd.ExecuteNonQuery();
            }
            Set("INSERT INTO history_files VALUES((SELECT min(seq) FROM messages WHERE owner=@owner),x'ff')");
            await Done(await Open(bounds.First,0,"未保留","unreadable"));
            Set("DELETE FROM history_files WHERE seq=(SELECT min(seq) FROM messages WHERE owner=@owner)");
            foreach (string source in new[]{"device_owners","web_runs"})
            {
                Set($"INSERT INTO {source}(owner,run) VALUES(@owner,'fixture')");
                ReadHistory();
                Check(!db.MaySaveDraft(next.Id) && !transcript.GetLogicalDescendants().OfType<Button>().Any(b =>
                    AutomationProperties.GetAutomationId(b)?.StartsWith("history.attachment.")==true),
                    source + " no local preview action");
                Set($"DELETE FROM {source} WHERE owner=@owner");
            }
        }
        Select(null,"");
        await OpenTemporaryChat();
        old.RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
        Check(TemporaryChatActive && !OwnedWindows.Any(),"retired action cannot open in temporary chat");
        DiscardTemporaryChat();
        Select(task,root);
        await Task.Delay(240);
        var active = await Open(seq,0,sample,"before-switch");
        Select(next,other);
        await Wait("navigation",()=>!active.IsVisible);
        Select(task,root);
        await Task.Delay(240);
        LocateInConversation("photo.png");
        await Wait("find name",()=>transcript.GetLogicalDescendants().OfType<SelectableTextBlock>().Any(t=>
            t.Text?.Contains("photo.png")==true && t.SelectionEnd-t.SelectionStart==9));
        Check(input.Text=="keep this" && input.SelectedText=="keep" && FlushDraft(),"search finds correct label, draft survives switch");
        capture(prefix+"find",this);
        // SmokeTest exits with the modal still open. The launcher also checks the process exit code.
        await Open(seq,1,"image","exit");
    }
}
#endif
