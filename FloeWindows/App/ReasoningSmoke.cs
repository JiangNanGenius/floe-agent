// SPDX-License-Identifier: MPL-2.0
#if DEBUG
using Avalonia.Automation;
using Avalonia.Input;
using Avalonia.Interactivity;
using Avalonia.VisualTree;

namespace Floe.Windows;

internal sealed partial class Workbench
{
    private async Task CheckReasoning(string stage,int port,Action<string,Window?> capture)
    {
        if (!Program.Smoke || ShowActivated || app.Active != null || app.Link != null || port is < 1 or > 65535)
            throw new InvalidOperationException();
        bool zh = stage.StartsWith("zh");
        prefs.Chinese = zh;
        prefs.Theme = zh ? "Light" : "Dark";
        prefs.Notifications = false;
        if (OperatingSystem.IsMacOS()) SystemDecorations = SystemDecorations.None;
        Width = zh ? 1150 : 740;
        Height = 978;
        Program.ApplyTheme(prefs);
        string endpoint = $"http://127.0.0.1:{port}/v1";
        var chat = new ModelProfile("chat","Completions",endpoint,"gpt-5.2","chat",false,ContextTokens:32768,MaxOutputTokens:2048);
        var responses = chat with { Id="responses", Name="Responses", Provider="responses" };
        var anthropic = chat with { Id="anthropic", Name="Messages", Provider="anthropic", Model="claude-opus-4-6" };
        var unknown = chat with { Id="unknown", Name="Legacy", Model="fixture" };
        void Check(bool ok,string name)
        {
            if (!ok) throw new InvalidDataException(name);
            File.AppendAllText(Path.Combine(db.DirectoryPath,"effort.log"),"PASS "+stage+" "+name+"\n");
        }
        async Task Wait(string name, Func<bool> done)
        {
            for(int i=0;!done();i++)
            {
                if(i>360) throw new TimeoutException(name);
                await Task.Delay(25);
            }
            await Task.Delay(175);
        }
        bool Shows(string? level) => effortButton is { IsEffectivelyVisible:true } b &&
            AutomationProperties.GetName(b)==T("思考强度","Reasoning effort")+" · "+EffortTitle(level);
        async Task<MenuItem> Pick(string? level,string? shot = null)
        {
            var button = effortButton!;
            await Wait("reasoning button",()=>button.IsEffectivelyVisible && button.IsEnabled);
            await PressDesktopButton(button);
            var flyout = (MenuFlyout)button.Flyout!;
            await Wait("reasoning menu",()=>flyout.IsOpen);
            var rows = flyout.Items.OfType<MenuItem>().ToArray();
            var row = rows.Single(i=>Equals(i.Header,EffortTitle(level)));
            Check(rows.Count(i=>i.Icon != null)==1 && (mode=="chat" ||
                !rows.Any(i=>Equals(i.Header,EffortTitle("fast")))), "valid choices and checkmark");
            // IsOpen can precede attachment and layout of the popup's visual root.
            await Wait("menu row layout", () => flyout.IsOpen && row.IsEffectivelyVisible &&
                row.Bounds.Width > 0 && row.Bounds.Height > 0 && TopLevel.GetTopLevel(row) is { } popup &&
                row.TranslatePoint(new Rect(row.Bounds.Size).Center,popup) != null);
            var host = TopLevel.GetTopLevel(row) ?? throw new InvalidDataException("Detached menu");
            var center = row.TranslatePoint(new Rect(row.Bounds.Size).Center,host)
                ?? throw new InvalidDataException("Menu layout changed");
            var hit = host.InputHitTest(center);
            Check(hit==row || row.GetVisualDescendants().Any(c=>c==hit),"menu pointer hit "+(level??"auto"));
            if (shot!=null && host is not Window && Environment.GetEnvironmentVariable("FLOE_TEST_IMAGES") is { } folder)
            {
                using var img = new Avalonia.Media.Imaging.RenderTargetBitmap(
                    new PixelSize((int)Math.Ceiling(host.Bounds.Width),(int)Math.Ceiling(host.Bounds.Height)));
                img.Render(host); img.Save(Path.Combine(folder,stage+"-"+shot+"-menu.png"));
            }
            using var pointer = new Pointer(Avalonia.Input.Pointer.GetNextFreeId(), PointerType.Mouse,true);
            row.RaiseEvent(new PointerPressedEventArgs(row,pointer,host,center,1,
                new PointerPointProperties(RawInputModifiers.LeftMouseButton,PointerUpdateKind.LeftButtonPressed),KeyModifiers.None));
            row.RaiseEvent(new PointerReleasedEventArgs(row,pointer,host,center,2,
                new PointerPointProperties(RawInputModifiers.None,PointerUpdateKind.LeftButtonReleased),KeyModifiers.None,MouseButton.Left));
            await Wait("choice "+level,()=>!flyout.IsOpen && Shows(level));
            if (shot!=null) capture(stage+"-"+shot,this);
            return row;
        }
        async Task Dispatch(string name, string? expected)
        {
            var old = selected?.Run;
            input.Text = name;
            await Wait("send ready",()=>send.IsEnabled);
            await PressDesktopButton(send);
            await Wait("done "+name,()=>app.Active==null && selected?.Run!=old);
            Check(selected?.Outcome=="completed" && db.PreviousEffort(selected)?.Level==expected,
                name+" completed with admitted effort");
        }
        void Use(ModelProfile profile,string taskMode)
        {
            prefs.Selected=profile.Id;
            db.Save(prefs);
            Select(null,"");
            mode=taskMode;
            LayoutApp();
        }

        if(stage.EndsWith("-reopen"))
        {
            Check(prefs.Current()==responses,"restored exact model");
            Use(responses,"plan");
            await Wait("plan binding",()=>Shows("high"));
            Check(db.EffortLevel(null,"plan",EffortBinding.ModelKey(responses))=="high","plan shares saved model");
            capture(stage+"-plan",this);
            await Pick(null,"automatic");
            await Dispatch("restored auto",null);
            var first=db.Threads().Single(t=>t.Title=="first chat");
            prefs.Selected=chat.Id;
            Select(first,"");
            await Wait("chat reopened",()=>Shows("fast"));
            Check(Shows("fast"),"chat preference survives restart");
            await Pick(null);
            await Dispatch("chat auto",null);
            Check(db.EffortLevel(first.Id,"chat",EffortBinding.ModelKey(chat))==null,"chat now automatic");
            return;
        }

        prefs.Models=[chat,responses,anthropic,unknown];
        Use(chat,"chat");
        await Wait("chat",()=>Shows(null));
        input.Text="unsent draft"; input.SelectionStart=0; input.SelectionEnd=6;
        var stale=await Pick("fast","chat");
        Check(input.Text=="unsent draft" && input.SelectedText=="unsent" && app.Active==null,"selection and draft intact");
        await Dispatch("first chat","fast");
        Check(Shows("fast"),"chat preference follows admission");
        Use(chat,"chat");
        await Wait("new chat",()=>Shows(null));
        Check(Shows(null),"previous chat isolated");
        await Pick("maximum");
        await Dispatch("second chat","maximum");
        await Wait("length boundary",()=>retry.IsEffectivelyVisible);
        await Pick("low");
        input.Text="not part of continuation";
        await PressDesktopButton(retry);
        await Wait("continued",()=>app.Active==null && !retry.IsEffectivelyVisible);
        Check(Shows("low") && input.Text=="not part of continuation" &&
              db.PreviousEffort(selected!)?.Level=="maximum","continuation preserves original choice and draft");
        input.Text="";
        Use(anthropic,"agent");
        await Wait("messages",()=>Shows(null));
        await Pick("maximum","messages");
        await Dispatch("messages","maximum");
        Use(responses,"agent");
        await Wait("responses",()=>Shows(null));
        await Pick("high","responses");
        stale.RaiseEvent(new RoutedEventArgs(MenuItem.ClickEvent));
        Check(Shows("high") && app.Active==null,"stale option rejected");
        input.Text="responses";
        await Wait("send",()=>send.IsEnabled);
        await PressDesktopButton(send);
        await Wait("active",()=>app.Active!=null && input.Text=="" && !effortButton!.IsEnabled);
        input.Text="queued response";
        await Wait("queue",()=>send.IsEnabled);
        await PressDesktopButton(send);
        await Wait("queued",()=>db.Waiting(selected!.Id).Count==1);
        var pending=db.Waiting(selected!.Id).Single();
        Check(db.PendingEffort(pending)?.Level=="high" && input.Text=="","queue retains admitted level");
        File.WriteAllText(Path.Combine(db.DirectoryPath,"release"),"");
        await Wait("queue consumed",()=>app.Active==null && selected?.Run==pending.Id);
        Check(selected?.Outcome=="completed" && db.PendingEffort(pending)==null,"queued request completed once");
        var owner = selected!;
        var saved = db.PreviousEffort(owner)!;
        var row = new WaitingInput(owner.Id,Store.Uuid(),Store.Uuid(),"waiting",false);
        db.QueueInput(row,new("user","waiting"),effort:saved);
        await Pick("low");
        Check(db.PendingEffort(row)==saved && db.PreviousEffort(owner)==saved,
            "changing preference preserves queued and recovery values");
        Check(!saved.Matches(responses with {BaseUrl=endpoint+"/changed"},"agent") &&
            !saved.Matches(chat,"agent") && !saved.Matches(responses,"chat"),"reject endpoint, protocol or mode change");
        db.RemoveWaiting(row);
        Check(db.PendingEffort(row)==null,"pending cleanup");
        await Pick("high");
        Use(unknown,"agent");
        await Wait("legacy",()=>effortQuery?.IsCompleted==true);
        Check(!effortButton!.IsVisible,"unsupported hidden");
        await Dispatch("legacy",null);
        Use(responses,"goal");
        Check(!effortButton!.IsVisible,"goal hidden");
        Use(responses,"agent");
        await Wait("finish",()=>Shows("high"));
        Check(Shows("high"),"return to selected model");
        var quiet=responses with { OmitReasoningParameters=true };
        db.CommitModel(prefs,responses,quiet,true);
        Use(quiet,"agent");
        Check(!effortButton!.IsVisible,"omit overrides saved preference");
        await Dispatch("omit reasoning",null);
        db.CommitModel(prefs,quiet,responses,true);
    }
}
#endif
