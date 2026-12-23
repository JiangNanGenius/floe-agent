// SPDX-License-Identifier: MPL-2.0
using Avalonia.Automation;
using Avalonia.Interactivity;
using Avalonia.LogicalTree;
using Avalonia.VisualTree;
using System.Text.Json.Nodes;

namespace Floe.Windows;

internal sealed partial class Workbench
{
    private async Task CheckGoals(string stage, int port, Action<string,Window?> capture)
    {
        if (!Program.Smoke || app.Link != null || app.Active != null) throw new InvalidOperationException();
        prefs.Chinese = stage != "resume";
        prefs.Theme = prefs.Chinese ? "Light" : "Dark";
        prefs.Notifications = false;
        Program.ApplyTheme(prefs);
        var profile = new ModelProfile("fixture", "Studio", $"http://127.0.0.1:{port}/v1","fixture","chat");
        prefs.Models.Clear(); prefs.Models.Add(profile); prefs.Selected = profile.Id;
        LayoutApp();
        Width = prefs.Chinese ? 1150 : 740; Height = 860;
        var a = Directory.CreateDirectory(Path.Combine(db.DirectoryPath,"Project-A")).FullName;
        var b = Directory.CreateDirectory(Path.Combine(db.DirectoryPath,"Project-B")).FullName;
        string file = Path.Combine(a,"keep.txt");
        string output = Path.Combine(a,"result.txt");
        const string draft = "Unsent draft only";
        await Task.Delay(310);
        void Check(bool ok, string name)
        {
            if (!ok) throw new InvalidDataException(name);
            File.AppendAllText(Path.Combine(db.DirectoryPath, stage+".log"), "PASS " + name + "\n");
        }
        async Task Wait(string name, Func<bool> ready)
        {
            for (int i=0; !ready(); i++) { if (i>500) throw new TimeoutException(name); await Task.Delay(25); }
            await Task.Delay(160);
        }
        Button By(Control view,string label) => view.GetLogicalDescendants().OfType<Button>().First(t =>
            AutomationProperties.GetName(t)==label || AutomationProperties.GetAutomationId(t)==label || t.Content as string==label);
        void ClickStale(Button btn) => btn.RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
        Goal Current() => db.GoalFor(selected!) ?? throw new InvalidDataException("No goal");
        void Refused(Action action,string label)
        {
            try { action(); }
            catch (InvalidOperationException) { Check(true,label); return; }
            throw new InvalidDataException(label);
        }
        void DraftSafe() => Check(input.Text==draft && attachments.SequenceEqual(new[]{file}) &&
            !db.History(selected!.Id).Any(m=>m.Content.Contains(draft) || m.Content.Contains("private fixture")),
            "draft text and attachments isolated");
        if (stage=="create")
        {
            File.WriteAllText(file,"private fixture");
            Select(null,a);
            db.ChooseFileReview(null,a,true);
            var modes=By(compose,"composer.mode");
            await PressDesktopButton(modes);
            var fly=(MenuFlyout)modes.Flyout!;
            await Wait("menu",()=>fly.IsOpen);
            var item=fly.Items.OfType<MenuItem>().Single(i=>i.Header is "目标");
            fly.Hide();
            item.RaiseEvent(new RoutedEventArgs(MenuItem.ClickEvent));
            await Wait("goal mode",()=>mode=="goal");
            input.Text="Create result.txt";
            await PressDesktopButton(send);
            await Wait("editor",()=>OwnedWindows.Count==1);
            var form=OwnedWindows.Single();
            var criteria=form.GetLogicalDescendants().OfType<TextBox>().Last();
            var start=By(form,"开始执行");
            Check(!start.IsEnabled && app.Active==null && !db.Threads().Any(),"empty criteria cannot start");
            criteria.Text=string.Join("\n",Enumerable.Range(1,9));
            await Task.Delay(100);
            Check(!start.IsEnabled,"more than eight criteria rejected");
            criteria.Text="File exists";
            await Task.Delay(150);
            capture("set-zh",form);
            await PressDesktopButton(start);
            await Wait("file approval",()=>app.Pending!=null);
            var g=Current();
            Check(g.State=="working" && app.Pending!.LocalOnly && !File.Exists(output),"local-only file approval preserved");
            capture("working-zh",this);
            var remote=await app.HandleRemote("fixture",new JsonObject{
                ["operation"]="resolveApproval",["conversationID"]=g.Owner,["runID"]=g.Run,
                ["operationID"]=Store.Uuid(),["callID"]=app.Pending!.Id,["decision"]=new JsonObject{["allow"]=true}});
            Check((string?)remote["approval"]?["resolution"]=="notPending" && !app.Pending.Answer.Task.IsCompleted,
                "remote cannot approve a local goal");
            await PressDesktopButton(By(goalPanel,"暂停"));
            await Wait("pause",()=>app.Active==null && !runningGoal);
            Check(Current().State=="paused" && !File.Exists(output) && !retry.IsVisible,"pause cancels pending write");
            input.Text=draft;
            AttachFiles([file]);
            await Task.Delay(200);
            capture("paused-zh",this);
            var next=new Conversation(Store.Uuid(),"Second goal",b,"goal",Store.Now,Store.Uuid(),"running");
            var turn=new GoalTurn(new("Other goal","Only B"),Store.PlanStamp(b)!.Value,null);
            Refused(()=>db.StartRun(next,new("user","remote"),new("peer","p","grant",b,turn.Stamp,true),goal:turn),
                "remote cannot admit goal");
            Refused(()=>db.StartRun(next,new("user","web"),null,webOperation:Store.Uuid(),goal:turn),
                "web cannot admit goal");
            var fixture=next with { Id=Store.Uuid(), Run=Store.Uuid() };
            db.StartRun(fixture,new("user","fixture"),null,goal:turn);
            db.FinishGoal(fixture with {Outcome="completed"},"Completed");
            var due=db.GoalFor(fixture)!;
            Check(due.State=="due","first answer alone is never completion");
            Refused(()=>db.ChangeGoal(fixture,due,"accept",accepted:[true]),"first answer cannot be accepted as a check");
            var check=fixture with {Run=Store.Uuid()};
            db.StartRun(check,new("user","verification"),null,goal:new(due.Spec,due.Stamp,due,true));
            db.FinishGoal(check with {Outcome="failed"},"Partial output");
            var blocked=db.GoalFor(check)!;
            Check(blocked.State=="blocked","failed verification does not pass or loop");
            Refused(()=>db.StartRun(check with {Run=Store.Uuid()},new("user","repeat"),null,
                goal:new(blocked.Spec,blocked.Stamp,blocked,true)),"blocked verification cannot repeat itself");
            db.Delete(fixture.Id);
            db.StartRun(next,new("user","Second goal"),null,goal:turn);
            Refused(()=>db.StartRun(next,new("user","duplicate"),null,goal:turn),"lost acknowledgement cannot replay initial turn");
            return;
        }

        Check(selected?.Root==a && app.Active==null,"restart restores selection without execution");
        var task=selected!;
        var other=db.Threads().Single(t=>t.Root==b);
        DraftSafe();
        if (stage=="resume")
        {
            Check(Current().State=="paused" && db.GoalFor(other)?.State=="interrupted","paused and interrupted survive restart");
            var stale=By(goalPanel,"Continue");
            var before=Current();
            await PressDesktopButton(By(goalPanel,"Edit"));
            await Wait("edit",()=>OwnedWindows.Count==1);
            var editor=OwnedWindows.Single();
            editor.GetLogicalDescendants().OfType<TextBox>().Last().Text="File exists\nContents match";
            await PressDesktopButton(By(editor,"Save"));
            await Wait("saved",()=>Current().Spec.Items.Length==2);
            ClickStale(stale);
            Check(app.Active==null && Current().State=="paused" && Current().Revision>before.Revision,"edit invalidates old card without starting");
            var changed=Current();
            var resume=new GoalTurn(changed.Spec,changed.Stamp,changed);
            var run=task with { Run=Store.Uuid(), Outcome="running" };
            Refused(()=>db.StartRun(run,new("user","old"),null,goal:new(before.Spec,before.Stamp,before)),"old revision refused");
            Refused(()=>db.StartRun(other with {Run=Store.Uuid()},new("user","wrong owner"),null,goal:resume),"different owner refused");
            Directory.Move(a,a+"-old");
            try
            {
                Directory.CreateDirectory(a);
                Refused(()=>db.StartRun(run,new("user","wrong root"),null,goal:resume),"replaced root refused");
            }
            finally { Directory.Delete(a); Directory.Move(a+"-old",a); }
            db.FlagHistory(task.Id,"archived");
            try { Refused(()=>db.StartRun(run,new("user","archived"),null,goal:resume),"archived goal refuses stale resume"); }
            finally { db.FlagHistory(task.Id,null); }
            var action=By(goalPanel,"Continue");
            await PressDesktopButton(action);
            ClickStale(action);
            await Wait("renewed approval",()=>app.Pending?.LocalOnly==true);
            Check(!File.Exists(output),"continue does not inherit approval");
            capture("approval-en",this);
            await PressDesktopButton(By(review,"Allow once"));
            await Wait("follow-up",()=>app.Active==null && !runningGoal);
            Check(Current().State=="review" && db.RunAnswer(selected!)=="Read result.txt: only once" &&
                File.ReadAllText(output)=="only once","work and read-only pass lead to review, not success");
            Check(db.History(selected!.Id).Any(m=>m.Role=="activity" && m.Content=="goal.verify") &&
                !db.History(selected!.Id).Any(m=>m.Role=="user" && m.Content.Contains("Read-only check.")),
                "automatic check is an activity, not a user message");
            Refused(()=>db.ChangeGoal(selected!,Current(),"accept",accepted:[true,false]),"partial acceptance refused");
            DraftSafe();
            capture("review-en",this);
            return;
        }
        if (stage=="accept")
        {
            var before=Current();
            Check(before.State=="review" && before.Spec.Items.Length==2,"pending review survives restart");
            await PressDesktopButton(remoteFilter);
            await Wait("center",()=>inCenter);
            await PressDesktopButton(By(centerFilters,"需核对"));
            await Wait("review filter",()=>centerPage==CenterPage.Resume);
            Check(By(centerRows,"Create result.txt").IsEffectivelyVisible && By(centerRows,"Second goal").IsEffectivelyVisible,
                "review filter lists pending acceptance and interrupted goals");
            capture("center-zh",this);
            await PressDesktopButton(By(centerRows,"Create result.txt"));
            await Wait("return from center",()=>!inCenter);
            var reviewButton=By(goalPanel,"验收");
            await PressDesktopButton(By(projects,"Second goal"));
            await Wait("switch B",()=>selected?.Id==other.Id);
            ClickStale(reviewButton);
            Check(OwnedWindows.Count==0 && Current().State=="interrupted" && input.Text=="" && attachments.Count==0,
                "prior project card and drafts cannot act in B");
            await PressDesktopButton(By(goalPanel,"停止"));
            await Wait("stopped",()=>Current().State=="stopped");
            await PressDesktopButton(remoteFilter);
            await Wait("center again",()=>inCenter);
            await PressDesktopButton(By(centerFilters,"需核对"));
            await Wait("second review filter",()=>centerPage==CenterPage.Resume);
            Check(!centerRows.GetLogicalDescendants().OfType<Button>().Any(btn=>AutomationProperties.GetName(btn)=="Second goal"),
                "stopped goal leaves review filter");
            await PressDesktopButton(By(centerRows,"Create result.txt"));
            await Wait("return A",()=>selected?.Id==task.Id);
            await PressDesktopButton(By(goalPanel,"验收"));
            await Wait("acceptance",()=>OwnedWindows.Count==1);
            var form=OwnedWindows.Single();
            var items=form.GetLogicalDescendants().OfType<CheckBox>().ToArray();
            var confirm=By(form,"确认达标");
            Check(items.Length==2 && !confirm.IsEnabled,"explicit review required");
            await PressDesktopButton(items[0]);
            Check(!confirm.IsEnabled,"one criterion missing");
            await PressDesktopButton(items[1]);
            await Task.Delay(280);
            capture("confirm-zh",form);
            await PressDesktopButton(confirm);
            await Wait("verified",()=>Current().State=="completed");
            Refused(()=>db.ChangeGoal(task,before,"accept",accepted:[true,true]),"duplicate confirmation refused");
            DraftSafe();
            return;
        }
        Check(stage=="reopen" && Current().State=="completed" && db.GoalFor(other)?.State=="stopped",
            "completion and stop survive restart");
        capture("verified-zh",this);
        int count=db.History(task.Id).Count;
        await PressDesktopButton(By(goalPanel,"移除目标"));
        await Wait("remove",()=>OwnedWindows.Count==1);
        await PressDesktopButton(By(OwnedWindows.Single(),"确认"));
        await Wait("removed",()=>selected?.Mode=="agent");
        Check(db.GoalFor(task)==null && File.ReadAllText(output)=="only once" && count==db.History(task.Id).Count,
            "remove keeps files and history");
        DraftSafe();
    }
}
