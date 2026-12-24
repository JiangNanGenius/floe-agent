// SPDX-License-Identifier: MPL-2.0
#if DEBUG
using Avalonia.Automation;
using Avalonia.Controls.Documents;
using Avalonia.Interactivity;
using Avalonia.LogicalTree;
using Avalonia.VisualTree;

namespace Floe.Windows;

internal sealed partial class Workbench
{
    private async Task CheckScheduleRuns(string stage,int port,Action<string,Window?> capture)
    {
        if (!Program.Smoke || app.Active != null || app.Link != null) throw new InvalidOperationException();
        bool zh = stage.StartsWith("zh");
        prefs.Chinese = zh; prefs.Notifications = false; prefs.Theme = zh ? "Light" : "Dark";
        var model = new ModelProfile("fixture","Studio",$"http://127.0.0.1:{port}/v1","fixture","chat");
        prefs.Models.Clear(); prefs.Models.Add(model); prefs.Selected=model.Id;
        Program.ApplyTheme(prefs);
        LayoutApp();
        Width = zh ? 1150 : 740; Height=978;
        string Folder(string name) => Directory.CreateDirectory(Path.Combine(db.DirectoryPath,name,"Studio")).FullName;
        string root=Folder("Alpha"), other=Folder("Beta");
        string log=Path.Combine(db.DirectoryPath, stage+".log");
        void Check(bool ok,string name)
        {
            if (!ok) throw new InvalidDataException(name);
            File.AppendAllText(log,"PASS "+name+"\n");
        }
        async Task Wait(string name,Func<bool> condition)
        {
            for (int i=0; !condition(); i++)
            {
                if (i>480) throw new TimeoutException(name);
                await Task.Delay(25);
            }
            await Task.Delay(230);
        }
        static Button Named(Control parent,string label) => parent.GetLogicalDescendants().OfType<Button>()
            .Single(b=>b.IsEffectivelyVisible && (Equals(b.Content,label) || AutomationProperties.GetName(b)==label));
        static Button[] Openers(Window list) => list.GetLogicalDescendants().OfType<Button>()
            .Where(b=>AutomationProperties.GetAutomationId(b)=="schedule.openRun").ToArray();
        async Task<Window> Schedules(bool center)
        {
            if (center)
            {
                if (!inCenter) await PressDesktopButton(remoteFilter);
                await Wait("center",()=>inCenter);
                await PressDesktopButton(Named(centerActions,T("定时任务","Schedules")));
            }
            else
            {
                await PressDesktopButton(inspectorButton!);
                await Wait("inspector",()=>inspectorMenu?.IsOpen==true);
                var item=inspectorMenu!.Items.OfType<MenuItem>().Single(m=>AutomationProperties.GetAutomationId(m)=="workspace.task.schedules");
                item.RaiseEvent(new RoutedEventArgs(MenuItem.ClickEvent));
            }
            await Wait("schedules",()=>scheduleListWindow?.IsVisible==true);
            var list=scheduleListWindow!;
            list.Width=zh ? 690 : 420; list.Height=zh ? 680 : 550;
            await Task.Delay(300);
            return list;
        }
        async Task Run(Window list)
        {
            await PressDesktopButton(Named(list,T("立即运行","Run now")));
            await Wait("manual run",()=>!list.IsVisible && app.Active==null && !scheduleStarting);
        }
        static bool Contains(Window window,string text) => window.GetLogicalDescendants().OfType<TextBlock>().Any(t=>t.Text==text);
        static string VisibleText(SelectableTextBlock block) => block.Inlines is {Count:>0} spans
            ? string.Concat(spans.OfType<Run>().Select(r=>r.Text)) : block.Text ?? "";
        bool AtResult(long seq) => selected?.Root==root && !OnPage && mounted.TryGetValue(seq,out var control) &&
            control.TranslatePoint(default,scroll) is { } pos && pos.Y>=-2 && pos.Y<scroll.Bounds.Height;
        await Task.Delay(320);
        InitializeSchedules(Store.Now);
        if (!stage.EndsWith("reopen"))
        {
            var seed=db.New("Studio",root,"chat");
            Select(seed,root);
            var list=await Schedules(true);
            await PressDesktopButton(Named(list,T("新建","New")));
            await Task.Delay(200);
            var fields=list.GetLogicalDescendants().OfType<TextBox>().ToArray();
            fields.Single(b=>AutomationProperties.GetName(b)==T("标题","Title")).Text=T("整理周报","Weekly report");
            fields.Single(b=>AutomationProperties.GetName(b)==T("任务内容","Instructions")).Text="Weekly";
            await PressDesktopButton(Named(list,T("保存","Save")));
            await Task.Delay(200);
            Check(db.ScheduleEntries().Single().Owner==seed.Id && Openers(list).Length==0,"new schedule has no invented runs");
            await Run(list);
            await Run(await Schedules(false));
            var row=db.ScheduleEntries().Single();
            var history=db.ScheduleHistory(row.Id);
            Check(history.Count==2 && history.All(r=>r.State=="completed"),"two real scheduled turns with identical prompts");
            var newest=db.ScheduleOwner(seed.Id)!;
            var later=newest with {Run=Store.Uuid(),Outcome="running",Updated=Store.Now};
            db.StartRun(later,new("user","Later conversation"),null);
            for (int i=0;i<72;i++) db.Append(seed.Id,new("assistant","Later "+i));
            db.Put(later with {Outcome="completed"});
            var b=db.New("Studio",other,"chat");
            Select(b,other);
            var skipped=row with {Id=Store.Uuid(),Owner=b.Id,Plan=row.Plan with {Root=other,Stamp=SchedulePlan.FolderStamp(other)},Revision=0};
            db.CreateSchedule(skipped,null);
            db.RecordSchedule(skipped,Store.Now,"skipped");
            input.Text="Draft B";
            var path=Path.Combine(other,"keep.txt");
            File.WriteAllText(path,"not submitted");
            AttachFiles([path]);
            await Task.Delay(220);
            input.SelectionStart=1; input.SelectionEnd=4;
            Check(FlushDraft(),"save text, selection and attachment");
        }
        var plan=db.ScheduleEntries().Single(p=>p.Plan.Root==root);
        var receipts=db.ScheduleHistory(plan.Id);
        long first=db.ScheduleDestination(plan,receipts[1])!.Value.Sequence;
        long last=db.ScheduleDestination(plan,receipts[0])!.Value.Sequence;
        Check(first<last && last<db.TranscriptBounds(plan.Owner).Last-48,"separate result boundaries before later pages");
        var dialog=await Schedules(true);
        Check(Contains(dialog,T("最近运行","Recent Runs")) && Openers(dialog).Length==2 &&
            Contains(dialog,T("定时","Scheduled")+"  ·  "+ScheduleLabel("skipped")),"center recent runs with skipped slot excluded from navigation");
        var earlier=Openers(dialog).Last();
        earlier.BringIntoView();
        var recentScroll=dialog.GetLogicalDescendants().OfType<ScrollViewer>().First();
        recentScroll.ScrollToEnd();
        await Task.Delay(400);
        capture(stage+"-recent",dialog);
        if (stage.EndsWith("reopen"))
        {
            await PressDesktopButton(earlier);
            await Wait("history after restart",()=>AtResult(first));
            Check(selected?.Id==plan.Owner && moreRecent,"restart returns to exact earlier result");
            return;
        }
        var chatB=selected!;
        Directory.Move(root,root+".moved");
        try
        {
            Directory.CreateDirectory(root);
            await PressDesktopButton(earlier);
            Check(dialog.IsVisible && selected==chatB && db.ScheduleDestination(plan,receipts[1])==null,"replaced root blocked");
        }
        finally { Directory.Delete(root); Directory.Move(root+".moved",root); }
        db.FlagHistory(plan.Owner,"archived");
        await PressDesktopButton(earlier);
        Check(dialog.IsVisible && selected==chatB,"archived task cannot be restored by result");
        db.FlagHistory(plan.Owner,null);
        await PressDesktopButton(earlier);
        await Wait("older result",()=>AtResult(first));
        capture(stage+"-result",this);
        Check(AtResult(first) && selected?.Id==plan.Owner && moreRecent && mounted[first].GetVisualDescendants()
            .OfType<SelectableTextBlock>().Any(t=>VisibleText(t)=="First report"),"earlier result visibly positioned by run");
        input.Text="Draft A";
        await Task.Delay(200);
        var local=await Schedules(false);
        Check(Openers(local).Length==2 && !Contains(local,T("定时","Scheduled")+"  ·  "+ScheduleLabel("skipped")),
            "inspector shows only its own schedules");
        var stale=Openers(local).Last();
        await PressDesktopButton(Named(local,T("记录","History")));
        await Wait("history",()=>Contains(local,T("运行记录","Run history")));
        stale.RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
        Check(local.IsVisible && Openers(local).Length==2,"retired list action no-op");
        capture(stage+"-history",local);
        await PressDesktopButton(Openers(local).First());
        await Wait("latest result",()=>AtResult(last));
        Check(AtResult(last) && input.Text=="Draft A" && mounted[last].GetVisualDescendants().OfType<SelectableTextBlock>()
            .Any(t=>VisibleText(t)=="Second report"),"history opens exact second answer with same chat draft");
        Select(chatB,other);
        await Task.Delay(250);
        Check(input.Text=="Draft B" && input.SelectedText=="raf" && attachments.SequenceEqual([Path.Combine(other,"keep.txt")]),
            "other chat draft, selection and attachment restored");
        Check(db.ScheduleEntries().Count==2 && receipts.SequenceEqual(db.ScheduleHistory(plan.Id)) && app.Active==null &&
            FlushDraft(),"no schedule, receipt or execution created by opening");
    }
}
#endif
