// SPDX-License-Identifier: MPL-2.0
using Avalonia.Automation;
using Avalonia.Interactivity;
using Avalonia.LogicalTree;
using Avalonia.VisualTree;
using Microsoft.Data.Sqlite;

namespace Floe.Windows;

internal sealed partial class Workbench
{
    private async Task CheckPlans(string stage, int port, Action<string,Window?> capture)
    {
        if (!Program.Smoke || app.Link != null || app.Active != null) throw new InvalidOperationException();
        prefs.Chinese = stage != "retry";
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
        PlanReview Current() => db.ReviewFor(selected!) ?? throw new InvalidDataException("No active proposal");
        void DraftSafe() => Check(input.Text==draft && attachments.SequenceEqual(new[]{file}) &&
            !db.History(selected!.Id).Any(m=>m.Content.Contains(draft) || m.Content.Contains("private fixture")),
            "unsubmitted text and file stay with their original owner");
        if (stage=="create")
        {
            File.WriteAllText(file,"private fixture");
            Select(null,a);
            db.ChooseFileReview(null,a,true);
            var modes = By(compose,"composer.mode");
            await PressDesktopButton(modes);
            var fly = (MenuFlyout)modes.Flyout!;
            await Wait("mode menu",()=>fly.IsOpen);
            var plan = fly.Items.OfType<MenuItem>().Single(i=>i.Header is "计划");
            fly.Hide();
            plan.RaiseEvent(new RoutedEventArgs(MenuItem.ClickEvent));
            await Wait("plan mode",()=>mode=="plan");
            input.Text="Create a plan for A";
            await PressDesktopButton(send);
            await Wait("model plan",()=>app.Active==null && selected?.Outcome is "completed" or "failed");
            Check(Current().State=="pending" && !File.Exists(output) && db.FileReviewChoice(selected!.Id,a)==true,
                "model proposal creates no file and retains stricter project review");
            Check(Current().Body=="Write result.txt in A","newest proposal wins");
            input.Text=draft; input.SelectionStart=0; input.SelectionEnd=6;
            AttachFiles([file]);
            await Task.Delay(220);
            capture("review-zh",this);
            Check(!transcript.GetLogicalDescendants().OfType<SelectableTextBlock>().Any(c => c.Text?.Contains("plan.submit")==true),
                "no internal tool name in the transcript");
            var stale = By(planPanel,"确认并执行");
            await PressDesktopButton(By(planPanel,"收起"));
            await PressDesktopButton(By(planPanel,"重新查看计划"));
            ClickStale(stale);
            Check(Current().State=="pending" && app.Active==null,"hidden card is inert");
            var fromA=By(planPanel,"确认并执行");
            var t=db.New("Review B",b,"plan") with { Run = Store.Uuid(), Outcome="running" };
            db.StartRun(t,new("user","Review B"),null);
            string longPlan=string.Join("\n",Enumerable.Range(1,90).Select(i=>$"{i}. Only B · 核对项目资料和执行范围"));
            db.SaveProposal(t.Id,longPlan,t.Run,Store.PlanStamp(b));
            db.Append(t.Id,new("assistant",string.Join("\n\n",Enumerable.Range(1,50).Select(i=>$"第 {i} 段回复"))));
            t=t with { Outcome="completed" };
            db.Put(t);
            Select(t,b);
            await Task.Delay(200);
            ClickStale(fromA);
            Check(selected?.Id==t.Id && Current().Body==longPlan && app.Active==null,"old A action cannot start B");
            Width=740;
            await Task.Delay(330);
            double Y(Control c) => c.TranslatePoint(new Point(0,0),this)!.Value.Y;
            var preview=planPanel.GetLogicalDescendants().OfType<ScrollViewer>().Single();
            Check(Y(planPanel)>Y(title) && Y(planPanel)+planPanel.Bounds.Height<=Y(scroll)+1 &&
                Y(scroll)+scroll.Bounds.Height<=Y(compose)+1 && preview.Bounds.Height<=127 &&
                preview.ScrollBarMaximum.Y>0 && scroll.ScrollBarMaximum.Y>0,"bounded plan above history on narrow window");
            preview.ScrollToEnd();
            await Task.Delay(240);
            double cardTop=Y(planPanel);
            scroll.ScrollToHome();
            await Task.Delay(200);
            Check(preview.Offset.Y>0 && scroll.Offset.Y==0 && Math.Abs(Y(planPanel)-cardTop)<1,"plan scroll independent of reply");
            capture("long-zh",this);
            double priorHeight=scroll.Bounds.Height;
            await PressDesktopButton(By(planPanel,"收起"));
            await Task.Delay(200);
            Check(scroll.Bounds.Height>priorHeight && Y(planPanel)<Y(scroll),"collapse returns space to transcript");
            capture("collapsed-zh",this);
            await PressDesktopButton(By(planPanel,"重新查看计划"));
            await Task.Delay(180);
            Check(Current().Body==longPlan && Y(planPanel)<Y(scroll),"reopen restores linked revision");
            var beforeChange=By(planPanel,"确认并执行");
            var staleB=Current();
            void Refused(Action action,string test)
            {
                try { action(); }
                catch (InvalidOperationException) { Check(true,test); return; }
                throw new InvalidDataException(test);
            }
            Directory.Move(b,b+"-old");
            try
            {
                Directory.CreateDirectory(b);
                ClickStale(beforeChange);
                await Task.Delay(180);
                Check(app.Active==null && Current().State=="pending" && !By(planPanel,"确认并执行").IsEnabled,
                    "project replacement disables pending approval and blocks stale click");
                capture("changed-zh",this);
                Refused(()=>db.ConfirmProposal(t,staleB),"folder with same path but different identity cannot receive confirmation");
            }
            finally { Directory.Delete(b); Directory.Move(b+"-old",b); }
            Width=1150;
            RefreshPlanPanel();
            var accepted=db.ConfirmProposal(t,staleB);
            var lost=t with { Run=accepted.Operation, Mode="agent", Outcome="running" };
            Refused(()=>db.StartRun(lost,new("user","remote"),new("peer","p","grant",b,accepted.Stamp,true),plan:accepted),
                "remote cannot consume desktop confirmation");
            Refused(()=>db.StartRun(lost,new("user","web"),null,webOperation:Store.Uuid(),plan:accepted),
                "web cannot consume desktop confirmation");
            Check(db.PlanReceipt(t.Id,accepted.Operation)=="confirmed","foreign attempts do not advance the receipt");
            db.StartRun(lost,new("user","fixture admission"),null,plan:accepted);
            bool duplicate=false;
            try { db.StartRun(lost,new("user","fixture duplicate"),null,plan:accepted); }
            catch (InvalidOperationException) { duplicate=true; }
            Check(duplicate && db.PlanReceipt(t.Id,accepted.Operation)=="running" && db.History(t.Id).Count(m=>m.Content=="fixture admission")==1,
                "lost response after admission cannot duplicate execution");
            await PressDesktopButton(By(projects,"Create a plan for A"));
            await Wait("return A",()=>selected?.Root==a);
            DraftSafe();
            Check(input.SelectedText=="Unsent" && Current().State=="pending","switch back preserves range and unconfirmed plan");
            await PressDesktopButton(By(planPanel,"收起"));
            foreach (var scope in new[]{"remote","web","legacy"})
            {
                var sample=db.New(scope,b,"plan") with { Run=Store.Uuid(), Outcome="running" };
                db.StartRun(sample,new("user","fixture"),scope=="remote"?new("peer","p","grant",b,accepted.Stamp,true):null,
                    webOperation:scope=="web"?Store.Uuid():null);
                db.SaveProposal(sample.Id,"Display only",scope=="legacy"?null:sample.Run,accepted.Stamp);
                sample=sample with { Outcome="completed" };
                db.Put(sample);
                Check(db.ReviewFor(sample)==null,scope+" proposal remains read-only");
                db.Delete(sample.Id);
            }
            return;
        }
        Check(selected?.Root==a && app.Active==null,"restart restores A without launching");
        var owner=selected!;
        var item=Current();
        DraftSafe();
        var previous=db.Threads().Single(x=>x.Root==b);
        Check(db.ReviewFor(previous)?.State=="interrupted" && previous.Outcome=="interrupted",
            "unknown receipt resolved by previous run after reopen without replay");
        if (stage=="confirm")
        {
            Check(item.State=="pending" && !File.Exists(output) && planPanel.IsEffectivelyVisible &&
                planPanel.TranslatePoint(new Point(),this)!.Value.Y<scroll.TranslatePoint(new Point(),this)!.Value.Y,
                "process restart shows pending review above conversation without execution");
            await PressDesktopButton(By(projects,"Review B"));
            await Wait("check previous",()=>selected?.Id==previous.Id);
            Check(!retry.IsVisible && !planPanel.IsVisible && !planPanel.GetLogicalDescendants().OfType<Button>().Any(),"interrupted run offers no blind retry");
            capture("interrupted-zh",this);
            await PressDesktopButton(By(projects,"Create a plan for A"));
            await Wait("resume A",()=>selected?.Id==owner.Id);
            using var fixture=new SqliteConnection(new SqliteConnectionStringBuilder {
                DataSource=Path.Combine(db.DirectoryPath,"desktop.sqlite"),Pooling=false }.ToString());
            fixture.Open();
            using var cmd=fixture.CreateCommand();
            cmd.CommandText="CREATE TRIGGER break_admission BEFORE INSERT ON device_runs BEGIN SELECT RAISE(ABORT,'fixture'); END";
            cmd.ExecuteNonQuery();
            try
            {
                await PressDesktopButton(By(planPanel,"确认并执行"));
                await Wait("rollback",()=>Current().State=="confirmed" && !startingPlan);
                Check(db.History(owner.Id).Count(m=>m.Role=="user")==1 && !File.Exists(output),
                    "failed admission rolled back the user message and run");
                capture("retry-zh",this);
            }
            finally { cmd.CommandText="DROP TRIGGER break_admission"; cmd.ExecuteNonQuery(); }
            DraftSafe();
            return;
        }
        if (stage=="retry")
        {
            Check(item.State=="confirmed" && !File.Exists(output),"confirmed but not admitted never starts automatically");
            capture("retry-en",this);
            var action=By(planPanel,"Retry start");
            await PressDesktopButton(action);
            ClickStale(action);
            await Wait("original review",()=>app.Pending?.LocalOnly==true);
            Check(app.Active?.Run==item.Operation && !File.Exists(output),"agent retained original approval gate");
            capture("approval-en",this);
            await PressDesktopButton(By(review,"Allow once"));
            await Wait("completed",()=>app.Active==null && !startingPlan);
            ClickStale(action);
            Check(Current().Operation==item.Operation && Current().State=="completed" &&
                File.ReadAllText(output)=="only once" && db.History(owner.Id).Count(m=>m.Role=="user")==2,
                "double confirmation and stale click create one run and one file");
            DraftSafe();
            return;
        }
        Check(stage=="reopen" && item.State=="completed" && item.Operation==owner.Run &&
            db.RunAnswer(owner)=="executed" && !planPanel.IsVisible && !retry.IsVisible && File.ReadAllText(output)=="only once",
            "completed receipt and result survive process restart");
        capture("completed-zh",this);
    }
}
