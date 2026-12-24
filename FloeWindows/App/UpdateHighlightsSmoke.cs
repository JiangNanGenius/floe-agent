// SPDX-License-Identifier: MPL-2.0
#if DEBUG
using Avalonia.Automation;
using Avalonia.LogicalTree;
using Floe.Windows.Updates;

namespace Floe.Windows;

internal sealed partial class Workbench
{
    // Local test endpoint only. No install, download or application exit path in this fixture.
    private async Task CheckUpdateHighlights(int port, Action<string,Window?> capture)
    {
        if (!Program.Smoke || ShowActivated || app.Link != null || app.Active != null)
            throw new InvalidOperationException();
        var updater = new Updater(new UpdateOptions {
            InstallRoot=Path.Combine(db.DirectoryPath,"fixture"),
            FeedUrl=$"http://127.0.0.1:{port}/preview.json",
            AllowInsecureTransportForTesting=true
        });
        void Check(bool ok,string what)
        {
            if (!ok) throw new InvalidDataException(what);
            File.AppendAllText(Path.Combine(db.DirectoryPath,"updates.log"),"PASS "+what+"\n");
        }
        using var timeout = new CancellationTokenSource(TimeSpan.FromSeconds(55));
        bool busy = false;
        Task<bool> Show(FeedRelease release, CancellationToken? token=null) =>
            ConfirmUpdate(updater,release,token ?? timeout.Token,()=>busy);
        async Task<FeedRelease> Next() => await updater.CheckReleaseAsync(timeout.Token)
            ?? throw new InvalidDataException("expected signed offer");
        async Task<Window> Modal()
        {
            await Task.Delay(300);
            return OwnedWindows.Single(w=>w.IsVisible && !w.ShowActivated);
        }
        static IEnumerable<T> All<T>(Window window) where T:Control =>
            window.GetLogicalDescendants().OfType<T>();
        static string Visible(Window w) => string.Join("\n",All<TextBlock>(w).Select(t=>t.Text));
        static Task Press(Window w, string label) =>
            PressDesktopButton(All<Button>(w).Single(b=>b.Content as string==label));
        static ScrollViewer? Notes(Window w) => All<ScrollViewer>(w).SingleOrDefault(
            b=>AutomationProperties.GetAutomationId(b)=="update.notes");

        prefs.Chinese=true;
        Width=1150; Height=978;
        LayoutApp();
        var first=await Next();
        Check(first.Build==3 && first.Version=="1.2.0" && updater.IsPending(first),"highest eligible verified build");
        var shown=Show(first);
        var zh=await Modal();
        Check(Visible(zh).Contains("按正文找任务") && Visible(zh).Contains("安装 1.2.0") &&
            !Visible(zh).Contains("older") && Notes(zh)!=null,"only the selected release appears");
        capture("zh-wide",zh);
        await Press(zh,"取消");
        Check(!await shown,"cancel returns false");
        busy=true;
        Check(!await Show(first) && !OwnedWindows.Any(),"busy at entry");
        busy=false;
        Check(!await Show(first with {Version="1.3.0"}) && !await Show(first with {Build=4}),
            "unrelated release and same-version replacement refused");
        using (var expiry=new CancellationTokenSource())
        {
            shown=Show(first,expiry.Token);
            await Modal();
            expiry.Cancel();
            Check(!await shown.WaitAsync(timeout.Token),"expired check dismisses highlights");
        }
        shown=Show(first);
        await Modal();
        busy=true;
        Check(!await shown.WaitAsync(timeout.Token),"task starting during confirmation prevents install");
        busy=false;
        shown=Show(first);
        await Modal();
        var second=await Next();
        Check(second.Build==4 && !await shown.WaitAsync(timeout.Token) && !await Show(first),
            "a new check invalidates the visible offer and stale callbacks");

        prefs.Chinese=false;
        Width=740;
        LayoutApp();
        shown=Show(second);
        var en=await Modal();
        var scroll=Notes(en)!;
        Check(second.Notes.Length>8000 && Visible(en).Length<4600 && !Visible(en).Contains("omitted") &&
            Visible(en).Contains("Find a task") && Visible(en).Contains("https://example.invalid/") &&
            Visible(en).Contains("<b>") && !Visible(en).Contains('\u202e') &&
            !All<Button>(en).Any(b=>b is HyperlinkButton),"long input bounded and markup remains plain text");
        Check(scroll.Extent.Height>scroll.Viewport.Height,"long body scrolls");
        capture("en-compact",en);
        scroll.ScrollToEnd();
        await Task.Delay(220);
        Check(scroll.Offset.Y>0,"scroll reaches later highlights");
        capture("en-compact-scroll",en);
        await Press(en,"Confirm");
        Check(await shown && !app.Installing && !updating,"explicit confirm returns accepted to test only");

        var empty=await Next();
        shown=Show(empty);
        en=await Modal();
        Check(Notes(en)==null && Visible(en).Contains("Install 1.4.0 and restart?") &&
            !Visible(en).Contains("Find a task"),"missing notes keep original confirmation");
        capture("en-empty",en);
        await Press(en,"Cancel");
        Check(!await shown && ReleaseText(null)=="" && ReleaseText("  \r\n ")=="","empty and whitespace notes");
        foreach (string kind in new[]{"unsigned","tampered"})
        {
            bool refused=false;
            try { await updater.CheckReleaseAsync(timeout.Token); }
            catch (FeedVerificationException) { refused=true; }
            Check(refused && !await Show(empty) && !OwnedWindows.Any(),kind+" does not expose current or previous notes");
        }
        Check(await updater.CheckAsync(timeout.Token)==null && !OwnedWindows.Any(),"older build has no offer");
        Check(!app.Installing && !updating && app.Active==null,"no task or installer started");
    }
}
#endif
