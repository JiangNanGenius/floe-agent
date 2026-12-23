// SPDX-License-Identifier: MPL-2.0
using Avalonia.Automation;
using Avalonia.Interactivity;
using Avalonia.LogicalTree;
using Avalonia.VisualTree;

namespace Floe.Windows;

internal sealed partial class Workbench
{
    private async Task CheckCenterSearch(string stage, Action<string,Window?> capture,
        Action<bool,string> check, Func<string,Func<bool>,Task> wait)
    {
        if (!Program.Smoke || app.Active != null || app.Link != null) throw new InvalidOperationException();
        string Project(string parent) => Directory.CreateDirectory(Path.Combine(db.DirectoryPath,parent,"Studio")).FullName;
        string left = Project("Alpha"), right = Project("Beta");
        var a = db.New(T("装配日期","Assembly date"), left, "agent");
        var b = db.New(T("交付清单","Delivery list"), right, "chat");
        var source = db.New(T("备忘","Memo"), left, "agent");
        var archived = db.New(T("旧清单","Old list"), left, "agent");
        var other = db.New(T("采购","Purchasing"), left, "agent");
        var running = db.New(T("跟进","Follow-up"), left, "agent") with { Outcome="running", Run=Store.Uuid() };
        db.Put(running);
        string term = T("装配","assembly");
        db.Append(a.Id,new("activity",term));
        db.Append(a.Id,new("user","Task\n\n--- legacy.txt ---\n"+term+" hiddenMarker"));
        db.Append(a.Id,new("assistant",T("收到\n\n**装配**日期定在周五，待仓库确认。",
            "Received\n\n**Assembly** is due on Friday. Awaiting confirmation.")));
        for (int n=0;n<370;n++) db.Append(a.Id,new("assistant","Line "+n));
        db.Append(a.Id,new("assistant","~~~txt\ncode-target\n~~~"));
        db.Append(a.Id,new("assistant",T("再次确认装配计划","Check assembly plan again")));
        db.Append(a.Id,new("error","<html><body>hiddenMarker</body></html>"));
        db.Append(a.Id,new("activity","hiddenMarker"));
        db.Append(a.Id,new("user","hiddenMarker",Attachments:new("packing notes",["packing.txt"])));
        db.Append(a.Id,new("assistant","visible\n\n[unused]: https://hiddenMarker.invalid/"));
        db.Append(a.Id,new("user","⟨credential:12345678-1234-1234-1234-123456789abc⟩"));
        db.Append(a.Id,new("user","Password: hiddenMarker"));
        db.Append(b.Id,new("user",term+" · Beta only"));
        db.Append(source.Id,new("assistant","Not part of the shipment"));
        foreach (var row in new[]{archived,other,running})
        {
            db.Append(row.Id,new("user",term+T("清单，已核对"," checklist reviewed")));
            db.FlagHistory(row.Id,"archived");
        }
        db.New("⟨credential:12345678-1234-1234-1234-123456789abc⟩",left,"chat");
        db.New("Password: hiddenMarker",left,"chat");
        var grant = db.Grant("fixture",left,false);
        var foreign = db.New("Remote", left, "agent") with { Outcome="running",Run=Store.Uuid() };
        db.StartRun(foreign,new("user","remoteMarker"),grant);
        db.Put(foreign with { Outcome="completed" });
        Select(a,left); input.Text="Draft A"; check(FlushDraft(),"destination draft saved");
        Select(source,left); input.Text="Draft only"; input.SelectionStart=0; input.SelectionEnd=5;
        var file=Path.Combine(left,"draft.txt");
        File.WriteAllText(file,"Not a message");
        AttachFiles([file]);
        check(FlushDraft(),"source draft saved");
        Button ButtonAt(Control parent,string key) => parent.GetLogicalDescendants().OfType<Button>().Single(btn =>
            AutomationProperties.GetAutomationId(btn)==key || AutomationProperties.GetName(btn)==key || btn.Content as string==key);
        Task Click(Control parent,string key) => PressDesktopButton(ButtonAt(parent,key));
        Button RowOf(Conversation t) => ButtonAt(centerRows,"history."+t.Id);
        Button RestoreOf(Conversation t) => ButtonAt(centerRows,"center.restore."+t.Id);
        string SnippetOf(Conversation t) => centerRows.GetLogicalDescendants().OfType<TextBlock>()
            .Single(x=>AutomationProperties.GetAutomationId(x)=="center.snippet."+t.Id).Text!;
        bool Shows(params Conversation[] tasks) => centerRows.GetLogicalDescendants().OfType<Button>()
            .Select(x=>AutomationProperties.GetAutomationId(x)).Where(id=>id?.StartsWith("history.")==true &&
                !id.StartsWith("history.actions.")).ToHashSet().SetEquals(tasks.Select(t=>"history."+t.Id));
        bool Settled(string query) => inCenter && renderedTaskFilter==query &&
            centerSearch is {Hits:not null,Failed:false} state && state.Query==query;
        async Task SearchFor(string query)
        {
            centerQuery.Text=query;
            await wait("search "+query,()=>Settled(query));
        }
        bool Untouched() => selected==source && input.Text=="Draft only" && attachments.SequenceEqual([file]) && app.Active==null;
        void Stale(Button button) => button.RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
        await wait("project",()=>projects.IsAttachedToVisualTree());
        var folder=projects.GetLogicalDescendants().OfType<Button>().Single(x=>x.ContextMenu!=null && ToolTip.GetTip(x) as string==left);
        folder.ContextMenu!.Items.OfType<MenuItem>().Single(m=>m.Header as string==T("项目任务","Project tasks"))
            .RaiseEvent(new RoutedEventArgs(MenuItem.ClickEvent));
        await wait("project center",()=>centerRoot==left && inCenter);
        await SearchFor("hiddenMarker");
        check(Shows() && Untouched(),"raw files, legacy bytes, HTML, credentials, metadata and internal events excluded");
        await SearchFor("12345678");
        check(Shows(),"credential ID never matched in title or content");
        await SearchFor("Draft only");
        check(Shows(),"draft excluded");
        await SearchFor(source.Title);
        check(Shows(source) && !centerRows.GetLogicalDescendants().OfType<TextBlock>()
            .Any(t => AutomationProperties.GetAutomationId(t)?.StartsWith("center.snippet.") == true),
            "title-only match has no invented snippet");
        await SearchFor("packing notes");
        check(Shows(a) && !SnippetOf(a).Contains("hiddenMarker"),"attachment caption only");
        await SearchFor("remoteMarker");
        check(Shows(foreign) && !db.MaySaveDraft(foreign.Id),"visible remote task retains restrictions");
        var remote = RowOf(foreign);
        db.Withdraw(grant.Peer,grant.Project);
        Stale(remote);
        await wait("revoked",()=>Settled("remoteMarker") && Shows());
        check(Untouched() && !db.MaySaveDraft(foreign.Id),"revocation retires old result and grants nothing");
        await SearchFor("code-target");
        check(Shows(a) && SnippetOf(a)=="code-target","visible fenced code without delimiters");
        check(db.Threads("hiddenMarker").Count==0 && db.Threads("packing.txt").Single().Id==a.Id,
            "store query excludes hidden content and retains visible names");
        var delayed=RowOf(a);
        centerQuery.Text="hiddenMarker"; Stale(delayed);
        check(Untouched() && inCenter,"old click cannot open a different query");
        await wait("no match",()=>Settled("hiddenMarker") && Shows());
        check(centerRows.GetLogicalDescendants().OfType<TextBlock>().Any(t=>t.Text==T("无匹配结果","No matches")),
            "localized empty search");
        capture(stage+"-empty",this);
        for(int i=0;i<12;i++){centerQuery.Text="absent-"+i; await Task.Delay(7);}
        await SearchFor(term);
        check(Shows(a) && SnippetOf(a).Contains(T("周五","Friday")) && !SnippetOf(a).Contains("**"),
            "title and visible Markdown hit favor matching body across pages");
        check(Untouched() && centerRoot==left,"same-name project isolated after fast replacement");
        capture(stage+"-results",this);
        var unchangedRow = RowOf(a);
        var unchangedSearch = centerSearch;
        check(FlushDraft(), "draft saved while result is mounted");
        db.Append(b.Id,new("assistant","Unrelated update"));
        check(unchangedSearch == centerSearch && unchangedRow.IsAttachedToVisualTree(), "stable result remains attached");
        await PressDesktopButton(unchangedRow);
        bool Hit() => transcript.GetLogicalDescendants().OfType<SelectableTextBlock>().Any(x=>
            x.SelectionEnd-x.SelectionStart==term.Length && x.TranslatePoint(
                x.TextLayout.HitTestTextPosition(x.SelectionStart).Position,scroll) is { } p &&
                p.Y>=0 && p.Y<scroll.Viewport.Height && (x.Inlines?.Count>0 || x.Text?.Contains(T("周五","Friday"))==true));
        await wait("actual selected block",()=>!OnPage && selected==a && moreRecent && Hit());
        check(input.Text=="Draft A" && attachments.Count==0 && mounted.Count<=PageSize,"exact early match, bounded view, correct draft");
        capture(stage+"-hit",this);
        await PressDesktopButton(remoteFilter);
        await wait("search return",()=>Settled(term) && Shows(a));
        check(centerRoot==left && centerPage==CenterPage.All && centerQuery.Text==term,"return preserves project, category and query");
        await Click(centerFilters,T("所有项目","All projects"));
        await wait("all projects",()=>Settled(term) && Shows(a,b));
        check(RowOf(a)!=RowOf(b) && SnippetOf(b).Contains("Beta only"),"all matching tasks included");
        check(HistoryProject(left)=="Alpha/Studio" && HistoryProject(right)=="Beta/Studio",
            "same-name rows have distinct local parent labels even with older history");
        capture(stage+"-all",this);
        await Click(projects,"history."+source.Id);
        check(Untouched(),"back to original draft and attachment");
        await wait("source sidebar attached",()=>projects.IsAttachedToVisualTree() && projects.IsEffectivelyVisible);
        folder=projects.GetLogicalDescendants().OfType<Button>().Single(x=>x.ContextMenu!=null && ToolTip.GetTip(x) as string==left);
        folder.ContextMenu!.Items.OfType<MenuItem>().Single(m=>m.Header as string==T("项目任务","Project tasks"))
            .RaiseEvent(new RoutedEventArgs(MenuItem.ClickEvent));
        await wait("project returned",()=>inCenter && centerRoot==left && centerFilters.IsAttachedToVisualTree());
        await Click(centerFilters,T("已归档","Archived"));
        await SearchFor(term);
        check(Shows(archived,other,running) && !RestoreOf(running).IsEnabled,"archive only, running restore disabled");
        capture(stage+"-archive",this);
        await PressDesktopButton(RowOf(archived));
        Stale(RestoreOf(running));
        check(inCenter && Untouched() && db.HistoryFlags().Count==3,"archive row inert and running protected");
        var oldRestore=RestoreOf(archived);
        await Click(centerActions,"center.batch");
        Stale(oldRestore);
        check(selection?.Rows.Count==3 && centerRows.GetLogicalDescendants().OfType<Button>()
            .All(b=>b is CheckBox && b.ContextMenu==null) &&
            db.HistoryFlags().Count==3,"selection mode has no per-row actions");
        await Click(batchBar,T("全选","Select all"));
        check(selection!.Chosen.Keys.ToHashSet().SetEquals([archived.Id,other.Id]),"only eligible filtered rows selected");
        await SearchFor("hiddenMarker");
        check(selection==null && Shows(),"query change cancels stale selection");
        await SearchFor(term);
        oldRestore=RestoreOf(archived);
        db.Append(archived.Id,new("assistant","Revision"));
        Stale(oldRestore);
        await wait("revision",()=>Settled(term));
        check(db.HistoryFlags().Count==3,"stale archive version refused");
        await PressDesktopButton(RestoreOf(archived));
        await wait("single restore",()=>Settled(term) && Shows(other,running));
        check(!db.HistoryFlags().ContainsKey(archived.Id) && db.HistoryFlags().Count==2 &&
            centerRoot==left && centerPage==CenterPage.Archived && Untouched(),"restore stays scoped with original draft");
        capture(stage+"-restored",this);
        var menu=RowOf(other).ContextMenu!;
        menu.Items.OfType<MenuItem>().Single(x=>x.Header as string==T("恢复","Restore"))
            .RaiseEvent(new RoutedEventArgs(MenuItem.ClickEvent));
        await wait("menu restore",()=>Settled(term) && Shows(running));
        check(db.HistoryFlags().Keys.SequenceEqual([running.Id]) && Untouched(),"explicit menu restore stays in archive");
        centerQuery.Text="not finished";
        await Task.Delay(12);
        ReturnToTask();
        await Task.Delay(160);
        check(!OnPage && Untouched() && centerSearch==null,"late search retired after leaving");
        search.IsVisible=true; search.Text="hiddenMarker";
        await wait("sidebar safe",()=>sidebarSearch?.Hits?.Count==0);
        check(!projects.GetLogicalDescendants().OfType<Button>().Any() &&
              !threads.GetLogicalDescendants().OfType<Button>().Any(),"sidebar also excludes private body");
    }
}
