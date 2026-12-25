// SPDX-License-Identifier: MPL-2.0
#if DEBUG
using Avalonia.Input;
using Avalonia.Interactivity;
using Avalonia.LogicalTree;
using Avalonia.VisualTree;
using Microsoft.Data.Sqlite;

namespace Floe.Windows;

internal sealed partial class Workbench
{
    private async Task CheckQueueOrder(string stage, int port, Action<string,Window?> capture)
    {
        if (!Program.Smoke || app.Active != null || app.Link != null) throw new InvalidOperationException();
        bool zh = stage.StartsWith("zh");
        prefs.Chinese = zh;
        prefs.Theme = zh ? "Light" : "Dark";
        prefs.Notifications = false;
        prefs.QueueByDefault = true;
        var profile = new ModelProfile("fixture","Studio",$"http://127.0.0.1:{port}/v1","fixture","chat");
        prefs.Models.Clear(); prefs.Models.Add(profile); prefs.Selected = profile.Id;
        Program.ApplyTheme(prefs);
        LayoutApp();
        Width = zh ? 1150 : 740; Height = 978;
        string root = Directory.CreateDirectory(Path.Combine(db.DirectoryPath,"Studio")).FullName;
        string log = Path.Combine(db.DirectoryPath,stage+".log");
        string up=T("上移","Move up"), down=T("下移","Move down"), front=T("移到队首","Move to front");
        void Check(bool ok,string name)
        {
            if (!ok) throw new InvalidDataException(name);
            File.AppendAllText(log,"PASS "+name+"\n");
        }
        async Task Wait(string name,Func<bool> condition)
        {
            for (int i=0; !condition(); i++)
            {
                if (i>460) throw new TimeoutException(name);
                await Task.Delay(25);
            }
            await Task.Delay(170);
        }
        List<WaitingInput> Rows() => db.Waiting(selected!.Id);
        string Order() => string.Join(" ",Rows().Select(r=>r.Preview));
        async Task Send(string request)
        {
            input.Text=request;
            await Wait("send",()=>send.IsEnabled);
            await PressDesktopButton(send);
            await Wait("submitted "+request,()=>input.Text=="" && app.Active!=null);
        }
        Button Actions(string preview)
        {
            var index=Rows().FindIndex(q=>q.Preview==preview);
            return queuePanel.Children[index].GetLogicalDescendants().OfType<Button>().Single(b=>b.Flyout!=null);
        }
        MenuItem[] Options(string preview) => ((MenuFlyout)Actions(preview).Flyout!).Items.OfType<MenuItem>().ToArray();
        MenuItem Choice(string preview,string label) => Options(preview).Single(i=>Equals(i.Header,label));
        void Click(MenuItem item) => item.RaiseEvent(new RoutedEventArgs(MenuItem.ClickEvent));
        async Task Move(string preview,string label,string? shot=null)
        {
            var button=Actions(preview);
            await PressDesktopButton(button);
            var fly=(MenuFlyout)button.Flyout!;
            await Wait("menu",()=>fly.IsOpen);
            var row=Choice(preview,label);
            var host=TopLevel.GetTopLevel(row) ?? throw new InvalidDataException();
            var center=row.TranslatePoint(new Rect(row.Bounds.Size).Center,host)!.Value;
            var hit=host.InputHitTest(center);
            Check(hit==row || row.GetVisualDescendants().Any(x=>x==hit),preview+" menu hit "+label);
            if (shot!=null)
            {
                capture(stage+"-"+shot,this);
                if (host!=this && Environment.GetEnvironmentVariable("FLOE_TEST_IMAGES") is { } folder)
                {
                    using var image=new Avalonia.Media.Imaging.RenderTargetBitmap(
                        new PixelSize((int)Math.Ceiling(host.Bounds.Width),(int)Math.Ceiling(host.Bounds.Height)));
                    image.Render(host);
                    image.Save(Path.Combine(folder,stage+"-"+shot+"-menu.png"));
                }
            }
            using var pointer=new Pointer(Avalonia.Input.Pointer.GetNextFreeId(),PointerType.Mouse,true);
            row.RaiseEvent(new PointerPressedEventArgs(row,pointer,host,center,1,
                new PointerPointProperties(RawInputModifiers.LeftMouseButton,PointerUpdateKind.LeftButtonPressed),KeyModifiers.None));
            row.RaiseEvent(new PointerReleasedEventArgs(row,pointer,host,center,2,
                new PointerPointProperties(RawInputModifiers.None,PointerUpdateKind.LeftButtonReleased),KeyModifiers.None,MouseButton.Left));
            await Wait("menu closed",()=>!fly.IsOpen);
        }
        await Task.Delay(320);
        if (stage.EndsWith("-reopen"))
        {
            Check(selected?.Outcome=="cancelled" && app.Active==null && Order()=="Three One Two","cancelled order survives restart");
            Check(input.Text=="Keep draft" && Rows().All(r=>Options(r.Preview)
                .Select(i=>i.Header).SequenceEqual(new object[] { T("复制全文","Copy full text"), T("编辑","Edit") })),
                "restored draft and no sorting on review-only rows");
            capture(stage,this);
            return;
        }
        var owner=db.New("Studio",root,"chat");
        var other=db.New("Studio",root,"chat");
        Select(owner,root);
        await Send("Start");
        await Wait("first request",()=>File.Exists(Path.Combine(root,"Start-ready")));
        await Send("Alpha");
        string path=Path.Combine(root,"test.txt");
        File.WriteAllText(path,"Attachment contents");
        AttachFiles([path]);
        await Send("Bravo");
        await Send("Charlie");
        var start=app.Active!;
        var attachment=Rows().Single(r=>r.Attached);
        async Task ChangeCaption(string before,string after)
        {
            Click(Choice(before,T("编辑说明","Edit caption")));
            await Wait("caption dialog",()=>OwnedWindows.Any(w=>w.Title==T("编辑说明","Edit caption")));
            var window=OwnedWindows.Single(w=>w.Title==T("编辑说明","Edit caption"));
            var box=window.GetLogicalDescendants().OfType<TextBox>().Single();
            Check(box.Text==before,"caption editor excludes file body");
            box.Text=after;
            box.RaiseEvent(new KeyEventArgs { RoutedEvent=KeyDownEvent,Key=Key.Enter,KeyModifiers=KeyModifiers.Control });
            await Wait("caption saved",()=>editingQueue==null && !window.IsVisible);
            var saved=Rows().Single(r=>r.Attached);
            var value=db.WaitingMessage(saved);
            Check(saved==(attachment with { Preview=after }) && value?.Attachments?.Text==after &&
                value.Content==after+"\n\n--- test.txt ---\nAttachment contents" && db.History(owner.Id).Count==1,
                "only the queued caption changed");
        }
        await ChangeCaption("Bravo","修订 🌙");
        await ChangeCaption("修订 🌙","Bravo");
        var initial=Rows();
        var old=Choice("Charlie",up);
        Check(Order()=="Alpha Bravo Charlie" && Options("Alpha").All(i=>!Equals(i.Header,up) && !Equals(i.Header,front))
            && Options("Charlie").All(i=>!Equals(i.Header,down)),"edge actions and initial order");
        Select(other,root);
        Click(old);
        Check(Rows().Count==0 && db.Waiting(owner.Id).SequenceEqual(initial),"same title different conversation");
        Select(start,root);
        await Wait("rows",()=>queuePanel.Children.Count==3);
        input.Text="Draft";
        await Task.Delay(150);
        await Move("Alpha",down);
        Check(Order()=="Bravo Alpha Charlie","move down one");
        Click(old);
        Check(Order()=="Bravo Alpha Charlie","old action after switch ignored");
        var stale=Choice("Bravo",down);
        await Move("Charlie",up);
        Check(Order()=="Bravo Charlie Alpha","move up one");
        Click(stale);
        Check(Order()=="Bravo Charlie Alpha","stale order ignored");
        await Move("Alpha",front);
        Check(Order()=="Alpha Bravo Charlie","existing move to front");
        await Move("Bravo",up,"order");
        Check(Order()=="Bravo Alpha Charlie" && Rows()[0].Attached &&
            db.WaitingMessage(Rows()[0])!.Content.Contains("Attachment contents"),"attachment follows identity");
        await Move("Alpha",down,"middle");
        Check(Order()=="Bravo Charlie Alpha" && input.Text=="Draft" && db.History(owner.Id).Count==1,"ordered without sending or consuming draft");
        var final=Rows();
        Check(!db.ReorderWaiting(start,initial,initial[1],0) && !db.ReorderWaiting(start,final,final[0],2) &&
            !db.ReorderWaiting(start with { Run=Store.Uuid() },final,final[1],0) && Rows().SequenceEqual(final),
            "store rejects stale order, nonadjacent destination and changed run");
        using (var conn=new SqliteConnection(new SqliteConnectionStringBuilder
            {DataSource=Path.Combine(db.DirectoryPath,"desktop.sqlite"),Pooling=false}.ToString()))
        {
            conn.Open();
            using var cmd=conn.CreateCommand();
            cmd.CommandText="CREATE TRIGGER block_queue BEFORE UPDATE OF position ON pending_inputs WHEN OLD.preview='Bravo' BEGIN SELECT RAISE(ABORT,'fixture'); END";
            cmd.ExecuteNonQuery();
            bool failed=false;
            try { db.ReorderWaiting(start,final,final[1],0); }
            catch (SqliteException) { failed=true; }
            Check(failed && Rows().SequenceEqual(final),"rollback after first position changed");
            cmd.CommandText="DROP TRIGGER block_queue";
            cmd.ExecuteNonQuery();
        }
        if (ShowActivated) throw new InvalidOperationException("Must be nonactivating");
        int reads=0;
        const string url="https://example.invalid/transcript", slow=url+"/slow";
        var gate=new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        CancellationToken priorToken=default;
        bool delivered=false;
        messageLinkFixture = async (value,token) =>
        {
            reads++;
            if (value==slow)
            {
                priorToken=token;
                await gate.Task; // Intentionally let a stale response finish after cancellation.
                delivered=true;
            }
            else if (value!=url) throw new InvalidDataException("unexpected address");
            return TaskBrowserReader.Parse($"status=200 finalURL={value} contentType=text/html bytes=20 format=html startCharacter=0 nextOffset=none\n<p>{(value==slow ? "Late" : "Note")}</p>", CancellationToken.None);
        };
        static void Read(TextBox address, string value)
        {
            address.Text=value;
            address.RaiseEvent(new KeyEventArgs { RoutedEvent=KeyDownEvent, Key=Key.Enter });
        }
        async Task<TextBox> ReadInInspector()
        {
            await ChooseInspectorAction("browser");
            await Wait("reader",()=>taskBrowser!=null);
            var address=taskBrowser!.GetLogicalDescendants().OfType<TextBox>().Single(x=>
                Avalonia.Automation.AutomationProperties.GetName(x)==T("网址或搜索词","Address or search terms"));
            Read(address,url);
            await Wait("page read",()=>taskBrowser!.GetLogicalDescendants().OfType<TextBox>().Any(x=>x.IsReadOnly && x.Text=="Note"));
            return address;
        }
        AttachFiles([path]);
        await Task.Delay(200);
        input.SelectionStart=1; input.SelectionEnd=4;
        bool Intact() => input.Text=="Draft" && input.SelectedText=="raf" && attachments.SequenceEqual([path]);
        var originalAddress=await ReadInInspector();
        var priorPanel=taskBrowser!;
        Check(reads==1 && app.Active==start && input.Text=="Draft","original reader works in first round");
        capture(stage+"-reader-first",this);
        Read(originalAddress,slow);
        await Wait("pending request",()=>reads==2 && priorToken.CanBeCanceled);
        Check(Intact() && !priorToken.IsCancellationRequested,"draft intact with a pending read");
        var retiring=Choice("Bravo",down);
        File.WriteAllText(Path.Combine(root,"Start-go"),"");
        await Wait("first consumed",()=>File.Exists(Path.Combine(root,"Bravo-ready")) && Rows().Count==2);
        Click(retiring);
        Check(Order()=="Charlie Alpha" && app.Active?.Run==final[0].Id &&
            !db.ReorderWaiting(start,final,final[0],1),"claimed item cannot move");
        capture(stage+"-reader-next",this);
        Check(taskBrowser==null && !priorPanel.IsAttachedToVisualTree() && !inspector.IsVisible &&
            conversation.IsEffectivelyVisible && priorToken.IsCancellationRequested && Intact(),
            "new turn detaches and cancels previous reader without changing the draft");
        Read(originalAddress,url);
        Check(reads==2 && Intact() && app.Active?.Run==final[0].Id,
            "old run cannot read or mutate new task");
        var currentAddress=await ReadInInspector();
        var nextPanel=taskBrowser!;
        Check(reads==3 && nextPanel!=priorPanel && Intact() && Order()=="Charlie Alpha",
            "newly opened reader belongs to next round");
        gate.SetResult();
        await Wait("late response",()=>delivered);
        Read(originalAddress,url);
        Check(reads==3 && taskBrowser==nextPanel && currentAddress.Text==url &&
            nextPanel.GetLogicalDescendants().OfType<TextBox>().Single(x=>x.IsReadOnly).Text=="Note" &&
            selected?.Id==owner.Id && selected.Run==final[0].Id && Intact() && Order()=="Charlie Alpha",
            "late response and detached address cannot replace the current reader or alter queue");
        capture(stage+"-reader-reopened",this);
        File.WriteAllText(Path.Combine(root,"Bravo-go"),"");
        await Wait("queue drained",()=>app.Active==null && batch==null);
        Check(Rows().Count==0 && input.Text=="Draft" && db.History(owner.Id).Where(m=>m.Role=="user")
            .Select(m=>m.Content.Split('\n')[0]).SequenceEqual(new[]{"Start","Bravo","Charlie","Alpha"}),"real delivery order exactly once");
        Check(taskBrowser==null && !nextPanel.IsAttachedToVisualTree() && Intact() && reads==3,
            "subsequent turn retires an idle reader without dropping selection or attachment");
        messageLinkFixture=null;
        Select(other,root);
        await Send("Pause");
        await Wait("pause",()=>File.Exists(Path.Combine(root,"Pause-ready")));
        await Send("One");
        await Send("Two");
        await Send("Three");
        await Move("Three",up);
        await Move("One",down);
        var stopped=Choice("One",up);
        input.Text="Keep draft";
        await PressDesktopButton(stopRun);
        Click(stopped);
        await Wait("stopped",()=>app.Active==null && batch==null);
        Click(stopped);
        Check(Order()=="Three One Two" && selected?.Outcome=="cancelled" && input.Text=="Keep draft" && FlushDraft(),
            "stale move while stopping and after cancellation");
    }
}
#endif
