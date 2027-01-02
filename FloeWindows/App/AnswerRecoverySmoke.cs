// SPDX-License-Identifier: MPL-2.0
#if DEBUG
using Avalonia.Interactivity;
using Avalonia.VisualTree;

namespace Floe.Windows;

internal sealed partial class Workbench
{
    private async Task CheckAnswerRecovery(string stage, int port, Action<string,Window?> capture)
    {
        if (!Program.Smoke || app.Active != null || app.Link != null) throw new InvalidOperationException();
        bool zh = stage.StartsWith("zh");
        prefs.Chinese = zh;
        prefs.Theme = zh ? "Light" : "Dark";
        prefs.Notifications = false;
        var profile = new ModelProfile("fixture","Studio",$"http://127.0.0.1:{port}/v1","fixture","chat");
        prefs.Models.Clear(); prefs.Models.Add(profile); prefs.Selected = profile.Id;
        Program.ApplyTheme(prefs);
        LayoutApp();
        Width = zh ? 1150 : 740; Height = 978;
        string root = Directory.CreateDirectory(Path.Combine(db.DirectoryPath,"Studio")).FullName;
        string log = Path.Combine(db.DirectoryPath,stage+".log");
        const string draft = "Unsent draft";
        void Check(bool ok,string name)
        {
            if (!ok) throw new InvalidDataException(name);
            File.AppendAllText(log,"PASS "+name+"\n");
        }
        async Task Wait(string name,Func<bool> condition)
        {
            for (int i=0; !condition(); i++)
            {
                if (i>440) throw new TimeoutException(name);
                await Task.Delay(25);
            }
            await Task.Delay(180);
        }
        async Task Start(string request)
        {
            var first = db.New(request,root,"agent");
            Select(first,root);
            input.Text = request;
            await Wait("send",()=>send.IsEnabled);
            await PressDesktopButton(send);
        }
        bool Ready(bool cut) => app.Active == null && retry.IsEffectivelyVisible && recoverySlot.Child == retry &&
            retry.Content as string == (cut ? T("继续","Continue") : T("重试","Retry")) &&
            more.Flyout is MenuFlyout menu && menu.Items[0] == recoveryItem && Equals(recoveryItem?.Header,retry.Content);
        void Click(Button button) => button.RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
        await Task.Delay(350);
        if (stage.EndsWith("-cut"))
        {
            await Start("Project outline");
            await Wait("cut",()=>app.Active==null);
            Check(selected?.Outcome=="completed" && Ready(true),"positive length evidence and menu");
            input.Text = draft;
            await Task.Delay(220);
            Check(FlushDraft(),"save unrelated unsent draft");
            capture(stage,this);
            return;
        }
        if (stage.EndsWith("-done"))
        {
            Check(selected?.Outcome=="completed" && input.Text==draft && recoveryItem==null &&
                recoverySlot.Child==null,"success final on restart with unsent draft");
            return;
        }
        Check(input.Text==draft && Ready(true),"restart with outstanding continuation and draft");
        var task = selected!;
        var stalePage = retry;
        await PressDesktopButton(remoteFilter);
        ReturnToTask();
        Click(stalePage);
        Check(app.Active==null && input.Text==draft && Ready(true),"return from center retires old click");
        var old = retry;
        var oldMenu = recoveryItem!;
        Select(db.New("Other","","chat"),"");
        Click(old);
        oldMenu.RaiseEvent(new RoutedEventArgs(MenuItem.ClickEvent));
        Check(app.Active==null && selected?.Title=="Other" && recoverySlot.Child==null,"stale task and menu");
        Select(task,root);
        Check(input.Text==draft && Ready(true),"original draft after task switch");
        Check(db.RecoveryFor(task,profile with { Model="other" })==null,"wrong model rejected");
        using (var conn = new Microsoft.Data.Sqlite.SqliteConnection(new Microsoft.Data.Sqlite.SqliteConnectionStringBuilder
            { DataSource = Path.Combine(db.DirectoryPath,"desktop.sqlite"), Pooling=false }.ToString()))
        {
            conn.Open();
            using var cmd=conn.CreateCommand();
            void TestChange(string sql)
            {
                cmd.CommandText=sql;
                if (cmd.ExecuteNonQuery()!=1) throw new InvalidDataException();
            }
            TestChange("UPDATE messages SET content='Changed' WHERE role='assistant'");
            Check(db.RecoveryFor(task,profile)==null,"changed answer rejected");
            TestChange("UPDATE messages SET content='First part' WHERE role='assistant'");
            string step=db.BeginStep(task,"workspace.createFile");
            db.EndStep(task,step,"completed");
            Check(db.RecoveryFor(task,profile)==null,"tool history cannot be replayed");
            TestChange("DELETE FROM run_steps");
        }
        Directory.Move(root,root+".old");
        try
        {
            Directory.CreateDirectory(root);
            Click(retry);
            Check(app.Active==null && db.RecoveryFor(task,profile)==null,"root replacement");
        }
        finally { Directory.Delete(root); Directory.Move(root+".old",root); }
        await Task.Delay(5800); // Wait for the root-change notification to leave the window.
        LayoutApp();
        var path = Path.Combine(root,"unsent.txt");
        File.WriteAllText(path,"private fixture");
        AttachFiles([path]);
        await Wait("attachment",()=>Ready(true));
        input.SelectionStart=1; input.SelectionEnd=4;
        bool Preserved() => input.Text==draft && input.SelectedText=="nse" && attachments.SequenceEqual([path]);
        var action = retry;
        await PressDesktopButton(action);
        Click(action);
        await Wait("continuation in flight",()=>app.Recovering && app.Active!=null);
        Check(!send.IsEnabled && stopRun.IsVisible && recoverySlot.Child==null && Preserved(),"busy and draft visible");
        await Submit();
        Check(Preserved() && db.Waiting(task.Id).Count==0,"shortcut cannot enqueue draft");
        capture(stage+"-running",this);
        await Wait("continued",()=>app.Active==null);
        var stored=db.History(task.Id);
        Check(Preserved() && selected?.Run==task.Run && selected?.Outcome=="completed" &&
            stored.Count==3 && stored[0].Role=="user" && stored[1].Content=="First part" &&
            stored[2].Content=="Second part","same turn, only visible answer appended");
        Click(action);
        Check(recoverySlot.Child==null && recoveryItem==null && app.Active==null,"terminal cannot replay");
        await Start("Interrupted request");
        await Wait("interrupted",()=>app.Active==null);
        Check(Ready(true) && selected?.Outcome=="failed","interrupted stream offers continuation");
        await PressDesktopButton(retry);
        await Wait("continued stream",()=>app.Active==null);
        Check(selected?.Outcome=="completed" && db.History(selected.Id).Last().Content=="Rest of answer",
            "interrupted answer continued");
        await Start("Stopped request");
        await Wait("streaming",()=>app.Answer=="Partial");
        await PressDesktopButton(stopRun);
        await Wait("cancelled",()=>app.Active==null);
        Check(Ready(false) && selected?.Outcome=="cancelled" && !failedPrompt.IsVisible,"manual stop offers retry only");
        input.Text=draft;
        await Task.Delay(180);
        capture(stage+"-stop",this);
        var stopped=selected!;
        await PressDesktopButton(retry);
        await Wait("retry",()=>app.Active==null);
        Check(input.Text==draft && recoverySlot.Child==null && selected?.Run==stopped.Run &&
            db.History(stopped.Id).Count(m=>m.Role=="user")==1,"stop retry once, no duplicate input");
        await Start("Rejected request");
        await Wait("rejected",()=>app.Active==null);
        Check(Ready(false) && selected?.Outcome=="failed" && failedPrompt.Child is Button {IsEnabled:true},"edit and retry separate");
        input.Text=draft;
        await Wait("draft",()=>failedPrompt.Child is Button {IsEnabled:false});
        Check(Ready(false),"failure retry does not need empty editor");
        capture(stage+"-retry",this);
        var item=recoveryItem!;
        item.RaiseEvent(new RoutedEventArgs(MenuItem.ClickEvent));
        item.RaiseEvent(new RoutedEventArgs(MenuItem.ClickEvent));
        await Wait("menu retry",()=>app.Active==null);
        Check(input.Text==draft && selected?.Outcome=="completed" && recoverySlot.Child==null &&
            !failedPrompt.IsVisible && FlushDraft(),"menu retry succeeds without consuming draft");
    }
}
#endif
