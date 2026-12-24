// SPDX-License-Identifier: MPL-2.0
#if DEBUG
using Avalonia.Automation;
using Avalonia.Input;
using Avalonia.Interactivity;
using Avalonia.LogicalTree;
using Avalonia.VisualTree;
using Avalonia.Controls.Presenters;

namespace Floe.Windows;

internal sealed partial class Workbench
{
    private Func<string,CancellationToken,Task<TaskBrowserReader.Page>>? messageLinkFixture;

    private async Task CheckMessageLinks(Action<string,Window?> capture)
    {
        if (!Program.Smoke || ShowActivated || app.Active!=null || app.Link!=null) throw new InvalidOperationException();
        bool zh = Environment.GetEnvironmentVariable("FLOE_TEST_MESSAGE_LINKS")=="zh";
        prefs.Chinese = zh;
        prefs.Notifications = false;
        if (OperatingSystem.IsMacOS()) SystemDecorations = Avalonia.Controls.SystemDecorations.None;
        Width = zh ? 1150 : 740;
        Height = 978;
        string stage = zh ? "zh-wide-" : "en-compact-";
        void Check(bool ok,string label)
        {
            if (!ok) throw new InvalidDataException(label);
            File.AppendAllText(Path.Combine(db.DirectoryPath,"links.log"),"PASS "+stage+label+"\n");
        }
        async Task Wait(string label, Func<bool> ready)
        {
            for (int i=0; !ready(); i++)
            {
                if (i>160) { capture(stage+"failed",this); throw new TimeoutException(label); }
                await Task.Delay(25);
            }
            await Task.Delay(180);
        }
        const string origin = "https://example.invalid/";
        const string first = origin+"guide?edition=2", second=origin+"notes";
        string topic = T("项目指南","Project guide");
        string keyword = T("支架","Bracket");
        var reads = new List<string>();
        var gate = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        bool hold = false, cancelled = false;
        string html = "<title>"+topic+"</title><script>hidden</script>"+
            string.Concat(Enumerable.Range(1,110).Select(i => $"<p>{i} · "+
                (i is 3 or 48 or 105 ? keyword+" · " : "")+
                T("核实尺寸与交期，记录供应商的反馈。","Verify dimensions and delivery dates. Record supplier feedback.")+"</p>"))+
            "<a href='/notes'>"+T("附录","Notes")+"</a><a href='http://example.invalid/bad'>HTTP</a>"+
            "<a href='https://127.0.0.1/'>Local</a><a href='file:///bad'>File</a>";
        messageLinkFixture = async (address, token) =>
        {
            reads.Add(address);
            if (hold)
            {
                await gate.Task;
                cancelled = token.IsCancellationRequested;
            }
            if (address!=first && address!=second) throw new InvalidDataException();
            var content = address==first ? html : "<title>Notes</title><p>Second page.</p>";
            return TaskBrowserReader.Parse($"status=200 finalURL={address} contentType=text/html bytes=512 format=html startCharacter=0 nextOffset=none\n"+content, CancellationToken.None);
        };
        var task = db.New(topic,"","chat");
        var other = db.New("Other","","chat");
        for (int i=0; i<16; ++i) db.Append(task.Id,new("user",topic+" "+i));
        db.Append(task.Id,new("user",T("阅读 ","Read ")+second));
        db.Append(task.Id,new("assistant",$"[{topic}]({first})\n\nhttps://127.0.0.1/not-public\n\n`{origin}code`"));
        Select(task,"");
        await Task.Delay(350);
        input.Text = "Draft in A";
        input.SelectionStart = 0;
        input.SelectionEnd = 5;
        static string Value(SelectableTextBlock t) => t.Inlines is { Count:>0 } runs
            ? string.Concat(runs.OfType<Avalonia.Controls.Documents.Run>().Select(r=>r.Text)) : t.Text??"";
        SelectableTextBlock Line(string s) => transcript.GetLogicalDescendants().OfType<SelectableTextBlock>()
            .Single(t=>Value(t).Contains(s,StringComparison.Ordinal));
        void SendKey(Control c, Key key, KeyModifiers mods = KeyModifiers.None) =>
            c.RaiseEvent(new KeyEventArgs { RoutedEvent = KeyDownEvent, Key = key, KeyModifiers = mods });
        async Task Click(SelectableTextBlock text, string term, bool drag = false)
        {
            text.BringIntoView();
            await Task.Delay(160);
            int offset = Value(text).IndexOf(term,StringComparison.Ordinal)+1;
            var point = text.TranslatePoint(text.TextLayout.HitTestTextPosition(offset).Center,this)!.Value;
            Check(this.InputHitTest(point)==text,"visible inline hit "+term);
            using var pointer = new Pointer(Pointer.GetNextFreeId(),PointerType.Mouse,true);
            text.RaiseEvent(new PointerPressedEventArgs(text,pointer,this,point,1,
                new PointerPointProperties(RawInputModifiers.LeftMouseButton,PointerUpdateKind.LeftButtonPressed), KeyModifiers.None));
            if (drag)
            {
                point += new Vector(26,0);
                text.RaiseEvent(new PointerEventArgs(PointerMovedEvent,text,pointer,this,point,2,
                    new PointerPointProperties(RawInputModifiers.LeftMouseButton,PointerUpdateKind.Other),KeyModifiers.None));
            }
            text.RaiseEvent(new PointerReleasedEventArgs(text,pointer,this,point,3,
                new PointerPointProperties(RawInputModifiers.None,PointerUpdateKind.LeftButtonReleased),KeyModifiers.None,MouseButton.Left));
            await Task.Delay(220);
        }
        TControl Id<TControl>(string key) where TControl:Control => taskBrowser!.GetLogicalDescendants().OfType<TControl>()
            .Single(c=>AutomationProperties.GetAutomationId(c)=="reader."+key);
        TextBox? Article() => taskBrowser?.GetLogicalDescendants().OfType<TextBox>().FirstOrDefault(t=>t.IsReadOnly &&
            AutomationProperties.GetName(t)==T("网页正文","Page text"));
        Task ClickId(string id) => PressDesktopButton(Id<Button>(id));
        void Match(int number)
        {
            var article = Article()!;
            var viewer = Id<ScrollViewer>("scroll");
            var presenter = article.GetVisualDescendants().OfType<TextPresenter>().First();
            var point = presenter.TranslatePoint(presenter.TextLayout.HitTestTextPosition(article.SelectionStart).Center, viewer);
            Check(article.SelectedText==keyword && point is { Y:>=0 } p && p.Y<viewer.Viewport.Height &&
                taskBrowser!.GetLogicalDescendants().OfType<TextBlock>().Any(t=>t.Text==$"{number}/3"),
                "match "+number+" visible and exact");
        }
        await Click(Line("127.0.0.1"),"127.0.0.1");
        await Click(Line("invalid/code"),"invalid/code");
        Check(taskBrowser==null && reads.Count==0,"local and inline code not opened");
        foreach (string bad in new[]{"http://example.invalid/","https://a:b@example.invalid/","file:///bad",
            "https://[::1]/","https://10.0.0.1/","https://example.local/","https://example.invalid/?token=hidden"})
            Check(MessageDestination(bad)==null,"blocked destination");
        bool refused = false;
        try { TaskBrowserReader.Parse("status=200 finalURL=https://127.0.0.1/ contentType=text/plain bytes=10 format=html startCharacter=0 nextOffset=none\nno",default); }
        catch (InvalidDataException) { refused=true; }
        Check(refused,"unsafe final address refused");
        var link = Line(first);
        capture(stage+"message",this);
        await Click(link,topic,true);
        Check(taskBrowser==null && reads.Count==0,"dragging over a link does not open it");
        var original = scroll.Offset;
        await Click(link,topic);
        await Wait("open reader",()=>Article()!=null);
        Check(reads.SequenceEqual([first]) && !Article()!.Text!.Contains("hidden") &&
            taskBrowser!.GetLogicalDescendants().OfType<Button>().Count(b=>AutomationProperties.GetName(b)?.StartsWith("https://")==true)==1,
            "single guarded navigation, no script or unsafe destination");
        await ClickId("find");
        var query = Id<TextBox>("query");
        query.Text = "absent";
        await Task.Delay(180);
        Check(!Id<Button>("next").IsEnabled && !Id<Button>("previous").IsEnabled,"no match");
        query.Text = keyword;
        await Task.Delay(240);
        Match(1);
        await ClickId("next");
        await Task.Delay(200);
        Match(2);
        capture(stage+"find",this);
        SendKey(query,Key.F3,KeyModifiers.Shift);
        await Task.Delay(200);
        Match(1);
        await ClickId("previous");
        await Task.Delay(200);
        Match(3);
        SendKey(query,Key.Enter);
        await Task.Delay(200);
        Match(1);
        SendKey(query,Key.F3);
        await Task.Delay(200);
        Match(2);
        var pageScroll = Id<ScrollViewer>("scroll");
        var middle = pageScroll.Offset;
        var address = taskBrowser!.GetLogicalDescendants().OfType<TextBox>().First();
        address.Text = second;
        SendKey(address,Key.Enter);
        await Wait("new navigation",()=>Article()?.Text=="Second page.");
        await ClickId("back");
        await Task.Delay(300);
        Match(2);
        Check(Math.Abs(pageScroll.Offset.Y-middle.Y)<2 && middle.Y>0,"back restores exact vertical position");
        capture(stage+"back",this);
        await ClickId("forward");
        await Wait("forward",()=>Article()?.Text=="Second page.");
        await ClickId("back");
        await Task.Delay(260);
        Check(reads.Count==2 && Math.Abs(pageScroll.Offset.Y-middle.Y)<2,"forward/back no extra load");
        SendKey(query,Key.Escape);
        await Task.Delay(160);
        Check(!query.IsEffectivelyVisible && taskBrowser!=null,"escape dismisses find");
        SendKey(address,Key.F,KeyModifiers.Control);
        await Task.Delay(180);
        Check(query.IsEffectivelyVisible && query.IsFocused && !search.IsVisible,"Ctrl+F searches this page");
        var child = taskBrowser!.GetLogicalDescendants().OfType<Button>()
            .Single(b=>AutomationProperties.GetName(b)==second);
        pageScroll.ScrollToEnd();
        await Task.Delay(200);
        var bottom = pageScroll.Offset.Y;
        await PressDesktopButton(child);
        await Wait("relative page link",()=>Article()?.Text=="Second page.");
        await ClickId("back");
        await Task.Delay(260);
        capture(stage+"end",this);
        Check(reads.Count==3 && reads.Last()==second && Math.Abs(pageScroll.Offset.Y-bottom)<2 &&
            query.IsEffectivelyVisible && query.Text=="",
            $"relative link explicit, empty search bar and end position {bottom} -> {pageScroll.Offset.Y}");
        await ClickId("return");
        await Task.Delay(220);
        Check(taskBrowser==null && selected==task && scroll.Offset==original && input.Text=="Draft in A" &&
            input.SelectedText=="Draft","task, reading position and draft restored");
        capture(stage+"return",this);
        await Click(Line(second),second);
        await Wait("plain link",()=>Article()?.Text=="Second page.");
        await ClickId("return");
        await Click(link,topic);
        await Wait("quote",()=>Article()!=null);
        Article()!.SelectionStart = 0;
        Article()!.SelectionEnd = 1;
        await ClickId("quote");
        await Wait("quote returns",()=>taskBrowser==null);
        Check(input.Text=="Draft in A\n\n> 1\n"+T("来源","Source")+" · "+origin+"guide" &&
            app.Active==null && db.History(task.Id).Count==18,"explicit quote only, no query string or send");
        capture(stage+"quote",this);
        hold = true;
        await Click(link,topic);
        Check(taskBrowser!=null && reads.Count==6,"pending read");
        var detached = taskBrowser!;
        Select(other,"");
        input.Text="Draft B";
        gate.SetResult();
        await Wait("cancelled",()=>cancelled);
        SendKey(link,Key.Enter);
        Check(taskBrowser==null && selected==other && input.Text=="Draft B" && !detached.IsAttachedToVisualTree() &&
            reads.Count==6 && app.Active==null,"late result and detached link cannot affect another task");
    }
}
#endif
