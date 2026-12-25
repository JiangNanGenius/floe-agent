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
        if (Environment.GetEnvironmentVariable("FLOE_TEST_QUOTE_ATTACHMENT") is { } stageName)
        {
            var root=Path.Combine(Path.GetTempPath(),"A","Studio");
            var keep=Path.Combine(root,"Keep.txt");
            var beta=Path.Combine(Path.GetTempPath(),"B","Studio");
            const string prefix="A🚲BC";
            var excerpt="\n\n> 1\n"+T("来源","Source")+" · "+origin+"guide";
            if (stageName=="reopen")
            {
                await Task.Delay(350);
                var restored=prefix+string.Concat(Enumerable.Repeat(excerpt,4));
                var source=Snapshot().Files.Single();
                Check(selected is { Outcome:"completed" } && selected.Root==root && input.Text==restored &&
                    input.SelectionStart==3 && input.SelectionEnd==1 && attachments.SequenceEqual([keep]) &&
                    source.Relative=="Keep.txt" && source.Stamp==Store.PlanStamp(root) && source.Digest?.Length==64,
                    "reopened project draft has original selection and versioned attachment");
                capture(stage+"attached-reopened",this);
                await Click(Line(first),topic);
                await Wait("page after restart",()=>Article()?.Text?.StartsWith("1")==true);
                Article()!.SelectionStart=0;
                Article()!.SelectionEnd=1;
                await ClickId("quote");
                await Wait("reopened quote returns",()=>taskBrowser==null);
                Check(input.Text==restored+excerpt && input.SelectionStart==3 && input.SelectionEnd==1 &&
                    Snapshot().Files.SequenceEqual([source]) && reads.SequenceEqual([first]) && app.Active==null &&
                    input.IsFocused && FlushDraft(),"restored reference remains usable for a single quote");
                return;
            }
            var running=db.New("Project A",root,"chat") with { Run=Store.Uuid(), Outcome="running" };
            db.StartRun(running,new("user","Fixture"),null);
            db.Append(running.Id,new("assistant",$"[{topic}]({first})"));
            var done=running with { Outcome="completed", Updated=Store.Now };
            db.Put(done);
            Select(done,root);
            await Task.Delay(350);
            input.Text=prefix;
            await ChooseInspectorAction("files");
            T Find<T>(string name) where T:Control => workspaceBrowser!.GetLogicalDescendants().OfType<T>()
                .Single(x=>AutomationProperties.GetAutomationId(x)=="workspace."+name);
            await Wait("file list",()=>workspaceBrowser!=null && Find<ListBox>("entries").Items.Contains("Keep.txt"));
            Find<ListBox>("entries").SelectedIndex=Find<ListBox>("entries").Items.IndexOf("Keep.txt");
            await Wait("file preview",()=>workspaceBrowser!.GetLogicalDescendants().OfType<Button>()
                .Any(x=>AutomationProperties.GetAutomationId(x)=="workspace.attach" && x.IsEffectivelyVisible));
            await PressDesktopButton(Find<Button>("attach"));
            await Wait("file attached",()=>workspaceBrowser==null && input.IsFocused);
            var file=Snapshot().Files.Single();
            bool SameFile()=>attachments.SequenceEqual([keep]) && Snapshot().Files.SequenceEqual([file]);
            Check(file.Project==root && file.Relative=="Keep.txt" && file.Stamp==Store.PlanStamp(root) &&
                file.Digest?.Length==64 && SameFile(),"original project attachment pinned");
            var issues=new List<string>();
            void Observe(bool ok,string label)
            {
                File.AppendAllText(Path.Combine(db.DirectoryPath,"links.log"),
                    $"OBS {stage}{label} result={ok} selection={input.SelectionStart}/{input.SelectionEnd} files={attachments.Count}\n");
                if (!ok) issues.Add(label);
            }
            async Task<Button> Pick(bool menu)
            {
                if (menu)
                {
                    await ChooseInspectorAction("browser");
                    var address=taskBrowser!.GetLogicalDescendants().OfType<TextBox>().Single(x=>
                        AutomationProperties.GetName(x)==T("网址或搜索词","Address or search terms"));
                    address.Text=first;
                    SendKey(address,Key.Enter);
                }
                else await Click(Line(first),topic);
                await Wait("page",()=>Article()?.Text?.StartsWith("1")==true);
                var page=Article()!;
                page.Focus(); page.SelectionStart=0; page.SelectionEnd=1;
                await Wait("selected text",()=>Id<Button>("quote").IsEnabled);
                return Id<Button>("quote");
            }
            var expected=prefix;
            foreach (var (a,b,name) in new[]{(3,1,"reverse"),(1,1,"middle"),(1,3,"forward"),(-1,-1,"end")})
            {
                input.Focus();
                input.SelectionStart=a<0?expected.Length:a;
                input.SelectionEnd=b<0?expected.Length:b;
                var button=await Pick(name=="middle");
                if (a==3) capture(stage+"attached-before",this);
                await PressDesktopButton(button);
                await Wait("return after web quote",()=>taskBrowser==null);
                expected+=excerpt;
                Check(input.Text==expected && SameFile() && input.IsFocused && selected?.Run==done.Run &&
                    app.Active==null && FlushDraft(),"only selected source appended with existing file "+name);
                var saved=db.ReadDrafts().Single(d=>d.Slot==done.Id);
                Check(saved.Files.SequenceEqual([file]) && saved.Text==expected,"reference and quoted draft persisted "+name);
                Observe(input.SelectionStart==(a<0?expected.Length:a) && input.SelectionEnd==(b<0?expected.Length:b) &&
                    saved.Start==input.SelectionStart && saved.End==input.SelectionEnd,name);
                capture(stage+"attached-"+name,this);
            }
            var keepBytes=File.ReadAllBytes(keep);
            foreach (var reason in new[]{"changed","missing"})
            {
                input.Focus(); input.SelectionStart=3; input.SelectionEnd=1;
                var button=await Pick(false);
                try
                {
                    if (reason=="changed") File.WriteAllText(keep,"KEEP-MODIFIED");
                    else File.Delete(keep);
                    await PressDesktopButton(button);
                    await Task.Delay(600);
                    Observe(input.Text==expected && SameFile() && input.SelectionStart==3 && input.SelectionEnd==1,reason);
                    capture(stage+"attached-"+reason,this);
                    bool rejected=false;
                    try { await ReadAttachmentBytes(keep,1024); } catch (IOException) { rejected=true; }
                    Check(rejected && app.Active==null,"unchanged send protection "+reason);
                }
                finally { File.WriteAllBytes(keep,keepBytes); }
                if (taskBrowser!=null) await ClickId("return");
                Check(input.Text==expected && SameFile(),"failed quote preserves the exact draft "+reason);
            }
            input.Focus(); input.SelectionStart=3; input.SelectionEnd=1;
            var oldQuote=await Pick(false);
            var next=db.New("Project B",beta,"chat");
            Select(next,beta);
            input.Text="Separate";
            oldQuote.RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
            await Task.Delay(200);
            Check(selected==next && input.Text=="Separate" && attachments.Count==0,"old quote cannot follow same-name root");
            Select(done,root);
            await Wait("original draft",()=>input.Text==expected);
            Check(input.SelectionStart==3 && input.SelectionEnd==1 && SameFile() && reads.Count==7 &&
                reads.All(a=>a==first) && app.Active==null,"return to original selection and attachment without sending");
            Check(issues.Count==0 && FlushDraft(),"attached web quote checks: "+string.Join(", ",issues));
            return;
        }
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
        Check(conversation.IsVisible==zh && divider.IsVisible==zh && Id<Button>("expand").IsEffectivelyVisible==zh,
            "reader opens alongside a wide task and alone at compact width");
        capture(stage+"initial-reader",this);
        if (zh)
        {
            input.Focus();
            SendKey(input,Key.F,KeyModifiers.Control);
            var conversationQuery = conversation.GetLogicalDescendants().OfType<TextBox>().Single(t =>
                AutomationProperties.GetName(t)==T("会话内查找","Find in conversation"));
            await Wait("conversation focus",()=>conversationQuery.IsFocused);
            Check(!Id<TextBox>("query").IsEffectivelyVisible, "Ctrl F in the composer targets messages only");
            SendKey(conversationQuery, Key.Escape);
            await Wait("close message search",()=>!conversationQuery.IsEffectivelyVisible);
            var mountedArticle=Article()!;
            mountedArticle.SelectionStart=0; mountedArticle.SelectionEnd=1;
            await ClickId("expand");
            await Wait("expanded",()=>readerExpanded && !conversation.IsVisible && !divider.IsVisible);
            Check(Article()==mountedArticle && mountedArticle.SelectedText=="1" && reads.Count==1,
                "expand preserves article selection without reloading");
            capture(stage+"expanded",this);
            await ClickId("expand");
            await Wait("restored",()=>!readerExpanded && conversation.IsVisible && divider.IsVisible);
            Check(Article()==mountedArticle && mountedArticle.SelectedText=="1" && input.SelectedText=="Draft" && reads.Count==1,
                "collapse keeps both selections and original reader");
        }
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
        var sameReader = taskBrowser;
        if (zh) await Click(Line(second),second);
        else
        {
            address.Text = second;
            SendKey(address,Key.Enter);
        }
        await Wait("new navigation",()=>Article()?.Text=="Second page.");
        Check(sameReader==taskBrowser && reads.SequenceEqual([first,second]),
            "second navigation reuses the same reader without additional loads");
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
        if (zh)
        {
            // Both cases stay on one transcript page. Do not conflate an inspector
            // resize with a deliberate change in the left pane's reading position.
            foreach (bool find in new[] { false, true })
            {
                string tag = stage + (find ? "left-find" : "left-scroll");
                scroll.ScrollToEnd();
                await Wait("long conversation", () => scroll.Offset.Y > 50);
                int page = pageVersion;
                await ChooseInspectorAction("browser");
                await Wait("split reader", () => taskBrowser != null && divider.IsVisible && conversation.IsVisible);
                var top = Line(topic + " 0");
                bool Visible() => top.TranslatePoint(default,scroll) is { } pt &&
                    pt.Y >= -1 && pt.Y < scroll.Viewport.Height;
                TextBox? searchField = null;
                if (find)
                {
                    input.Focus();
                    SendKey(input,Key.F,KeyModifiers.Control);
                    searchField = conversation.GetLogicalDescendants().OfType<TextBox>().Single(t =>
                        AutomationProperties.GetName(t) == T("会话内查找","Find in conversation"));
                    await Wait("left find focus", () => searchField.IsFocused);
                    searchField.Text = topic + " 0";
                    await Wait("left match", () => Visible() && top.SelectionEnd > top.SelectionStart);
                    searchField.SelectAll();
                }
                else scroll.Offset = new(0,0);
                await Wait("read top in split", Visible);
                capture(tag+"-before",this);
                await ClickId("return");
                await Wait("reader closed", () => taskBrowser == null && !inspector.IsVisible);
                capture(tag+"-after",this);
                Check(page == pageVersion && Visible(), tag+" latest message position retained");
                Check(selected == task && input.Text == "Draft in A" && input.SelectedText == "Draft" &&
                    app.Active == null && reads.Count == 3, tag+" task and draft unchanged without a request");
                if (searchField != null)
                {
                    Check(searchField.IsFocused && searchField.SelectedText == topic+" 0" &&
                        top.SelectionEnd > top.SelectionStart, "search keeps focus, selection and match");
                    SendKey(searchField,Key.Escape);
                    await Wait("left search closed", () => !searchField.IsEffectivelyVisible);
                }
            }
        }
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
        var staleExpand=Id<Button>("expand");
        Select(other,"");
        staleExpand.RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
        Check(!readerExpanded && conversation.IsVisible && !divider.IsVisible,"stale expansion ignored");
        input.Text="Draft B";
        gate.SetResult();
        await Wait("cancelled",()=>cancelled);
        SendKey(link,Key.Enter);
        Check(taskBrowser==null && selected==other && input.Text=="Draft B" && !detached.IsAttachedToVisualTree() &&
            reads.Count==6 && app.Active==null,"late result and detached link cannot affect another task");
        if (!zh) return; // Two visible panes require the wide window.
        hold = false;
        Select(task,"");
        await Wait("restored quoted draft",()=>input.Text?.StartsWith("Draft in A\n\n> 1") == true);
        var draft = input.Text;
        await Click(Line(first),topic);
        await Wait("reader for independent queries",()=>Article()!=null && divider.IsVisible);
        var split = taskBrowser;
        await ClickId("find");
        var right = Id<TextBox>("query");
        right.Text = keyword;
        await Task.Delay(240);
        SendKey(right,Key.F3);
        await Task.Delay(200);
        Match(2);
        var webScroll = Id<ScrollViewer>("scroll");
        double y = webScroll.Offset.Y;
        await Click(Line(second),second);
        await Wait("appendix",()=>Article()?.Text=="Second page.");
        await ClickId("back");
        await Wait("article match restored",()=>right.Text==keyword && Math.Abs(webScroll.Offset.Y-y)<2);
        input.Focus();
        input.SelectionStart = 6;
        input.SelectionEnd = 8;
        SendKey(input,Key.F,KeyModifiers.Control);
        var left = conversation.GetLogicalDescendants().OfType<TextBox>().Single(t =>
            AutomationProperties.GetName(t)==T("会话内查找","Find in conversation"));
        await Wait("second left find",()=>left.IsFocused);
        var target = Line(topic+" 0");
        bool LeftHit() => target.TranslatePoint(default,scroll) is { } p && p.Y>=-1 &&
            p.Y<scroll.Viewport.Height && target.SelectionEnd>target.SelectionStart;
        left.Text = topic+" 0";
        await Wait("left hit with page search open",LeftHit);
        left.SelectAll();
        Check(left.IsFocused && taskBrowser==split && right.IsEffectivelyVisible && right.Text==keyword &&
            Math.Abs(webScroll.Offset.Y-y)<2 && y>0, "message find keeps reader at the same match");
        Match(2);
        capture(stage+"both-searches",this);
        right.Focus();
        SendKey(right,Key.F,KeyModifiers.Control);
        SendKey(right,Key.F3);
        await Task.Delay(200);
        Match(3);
        Check(right.IsFocused && left.Text==topic+" 0" && LeftHit(),"page find keeps the conversation hit");
        SendKey(right,Key.F3,KeyModifiers.Shift);
        await Task.Delay(200);
        Match(2);
        await ClickId("forward");
        await Wait("retained forward page",()=>Article()?.Text=="Second page.");
        await ClickId("back");
        await Wait("retained back position",()=>right.Text==keyword && Math.Abs(webScroll.Offset.Y-y)<2);
        Match(2);
        Check(taskBrowser==split && LeftHit() && reads.Count==8 && reads[6]==first && reads[7]==second,
            "two searches preserve web history without refetch");
        await ChooseInspectorAction("hide",stage+"hide-menu");
        await Wait("menu hides reader",()=>taskBrowser==null && !inspector.IsVisible);
        capture(stage+"menu-return",this);
        Check(left.IsFocused && left.SelectedText==topic+" 0" && LeftHit() && selected==task &&
            input.Text==draft && input.SelectedText=="in" && app.Active==null && reads.Count==8,
            "menu return retains latest message, find focus and later composer selection");
    }
}
#endif
