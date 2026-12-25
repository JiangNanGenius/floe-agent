// SPDX-License-Identifier: MPL-2.0
#if DEBUG
using Avalonia.Automation;
using Avalonia.Input;
using Avalonia.LogicalTree;
using System.Security.Cryptography;

namespace Floe.Windows;

internal sealed partial class Workbench
{
    private async Task CheckHolidays(Action<string,Window?> capture)
    {
        if (!Program.Smoke || ShowActivated || app.Link!=null || app.Active!=null || selected!=null ||
            prefs.Models.Count!=0) throw new InvalidOperationException();
        bool zh = prefs.Chinese = Environment.GetEnvironmentVariable("FLOE_TEST_HOLIDAYS")=="zh";
        string phase=Environment.GetEnvironmentVariable("FLOE_TEST_HOLIDAY_PHASE")!;
        string stage=zh ? "zh-wide":"en-compact";
        string log=Path.Combine(db.DirectoryPath,phase+".log");
        void Check(bool ok,string label)
        {
            if (!ok) throw new InvalidDataException(label);
            File.AppendAllText(log,$"PASS {stage} {phase} {label}\n");
        }
        async Task Wait(string name,Func<bool> ready)
        {
            for (int i=0; !ready();i++)
            {
                if (i>160) throw new TimeoutException(name);
                await Task.Delay(25);
            }
        }
        foreach (string file in new[] {"ornaments.png","dates.csv","fixed.csv","colors.csv","ribbons.png"})
        {
            using var resource=HolidayCalendar.Open(file);
            File.AppendAllText(log,$"SHA256 {file} {Convert.ToHexStringLower(SHA256.HashData(resource))}\n");
        }
        if (phase=="stage")
        {
            using var v=System.Text.Json.JsonDocument.Parse(File.ReadAllBytes(Environment.GetEnvironmentVariable("FLOE_TEST_THEME_VECTORS")!));
            var failures=new List<string>();
            using var ambient=System.Text.Json.JsonDocument.Parse(File.ReadAllBytes(Path.Combine(Path.GetDirectoryName(
                Environment.GetEnvironmentVariable("FLOE_TEST_THEME_VECTORS"))!,"ambient-vectors.json")));
            Check(v.RootElement.GetProperty("packages").GetArrayLength()>=86 &&
                ambient.RootElement.GetProperty("packages").GetArrayLength()>=52 &&
                v.RootElement.GetProperty("urls").GetArrayLength()>=26,"86 packages, 52 ambient and 26 URL cases present");
            foreach (var entry in v.RootElement.GetProperty("packages").EnumerateArray()
                .Concat(ambient.RootElement.GetProperty("packages").EnumerateArray()))
            {
                ThemePackage? item=null;
                try { item=ThemePackage.Read(System.Text.Encoding.UTF8.GetBytes(entry.GetProperty("text").GetString()!)); }
                catch (Exception ex) when (ex is not OutOfMemoryException) { }
                if ((item!=null)!=entry.GetProperty("valid").GetBoolean()) failures.Add(entry.GetProperty("case").GetString()!);
            }
            foreach (var entry in v.RootElement.GetProperty("urls").EnumerateArray())
            {
                string? url=null;
                try { url=ThemePackage.PublicSource(entry.GetProperty("url").GetString()!).AbsoluteUri; }
                catch (InvalidDataException) { }
                if (url!=entry.GetProperty("raw").GetString()) failures.Add("url "+entry.GetProperty("url"));
            }
            Check(failures.Count==0,"package and address vectors "+string.Join(",",failures));
            Check(ThemeCatalog.BuiltIn.Value.Daily.Count==5 &&
                ThemeCatalog.BuiltIn.Value.Select("spring_festival",[])==DesktopTheme.Floe &&
                ThemeCatalog.BuiltIn.Value.Select("unknown",[])==DesktopTheme.Floe,"five everyday choices, no seasonal or unknown key");
        }
        testThemeFile=Environment.GetEnvironmentVariable("FLOE_TEST_THEME_PACK");
        var dates=HolidayCalendar.Shared.Value ?? throw new InvalidDataException("dates");
        int? On(int year,int month,int day) => dates.Index(new(year,month,day));
        Check(On(2026,12,24)==21 && On(2028,12,24)==21 && On(2026,12,25)==22 &&
            On(2026,12,23)==null,"winter and ordinary days");
        foreach (var eve in new DateOnly[]{new(2026,2,16),new(2027,2,5)})
            Check(dates.Index(eve)==2 && Enumerable.Range(1,3).All(i=>dates.Index(eve.AddDays(i))==3),
                $"lunar eve and Spring Festival {eve.Year}");
        Check(On(2028,5,28)==12 && On(2028,6,27)==null && On(2039,6,26)==null &&
            On(2044,8,29)==null && On(2047,6,27)==null,"no leap-month repetition");
        Check(On(2026,4,5)==7 && On(2029,2,14)==3 && On(2031,1,1)==1 && On(2031,10,1)==15 &&
            On(2033,2,14)==4 && On(2033,6,1)==12 && On(2033,10,1)==17 && On(2037,2,14)==2 &&
            On(2040,2,14)==3 && On(2041,9,10)==15 && On(2048,2,14)==3 && On(2050,1,1)==1,
            "all calendar conflict winners");
        Check(On(2024,12,24)==21 && On(2051,12,25)==22 && On(2051,4,5)==null,
            "outside range uses fixed dates only");
        try
        {
            using var corrupt=new MemoryStream("20261225,48\n"u8.ToArray());
            using var good=HolidayCalendar.Open("fixed.csv");
            HolidayCalendar.Parse(corrupt,good);
            throw new InvalidOperationException();
        }
        catch (InvalidDataException) { Check(true,"invalid sprite refused"); }

        prefs.Theme = zh ? "Light" : "Dark";
        prefs.Notifications = false;
        Program.ApplyTheme(prefs);
        if (OperatingSystem.IsMacOS()) SystemDecorations=Avalonia.Controls.SystemDecorations.None;
        Width=zh ? 1150:740;
        Height=zh ? 978:600;
        DateTime now = phase=="reopen" ? new(2026,12,25,10,0,0) : new(2026,12,23,12,0,0);
        holidayTime=()=>now;
        holidayMotion=phase!="send";
        if (phase=="send")
        {
            prefs.Models.Add(new("fixture","Studio","https://example.invalid/v1","fixture","chat"));
            prefs.Selected="fixture";
        }
        LayoutApp();
        await Task.Delay(420);
        HolidayMark Badge()=>welcomeMark ?? throw new InvalidDataException("missing home");
        async Task Settings(bool enable,bool save)
        {
            await PressDesktopButton(this.GetLogicalDescendants().OfType<Button>()
                .Single(b=>AutomationProperties.GetAutomationId(b)=="sidebar.settings"));
            await Wait("settings",()=>OwnedWindows.Count==1);
            var w=OwnedWindows.Single();
            if (!zh) { w.Width=570; w.Height=430; }
            await Task.Delay(280);
            Check(!atmosphere.Running,"settings pauses background particles");
            if (w.ClientSize.Width<740)
            {
                Check(SettingsTarget(w,"page.0") is Button { IsEffectivelyVisible:true },"compact starts at categories");
                await PressDesktopButton((Button)SettingsTarget(w,"page.0")!);
                await Wait("general mounted",()=>SettingsTarget(w,"holiday") is ToggleSwitch liveToggle &&
                    TopLevel.GetTopLevel(liveToggle)==w && liveToggle.IsEffectivelyVisible && liveToggle.Bounds.Width>0);
            }
            var toggle=(ToggleSwitch)SettingsTarget(w,"holiday")!;
            Check(!w.ShowActivated && toggle.IsChecked==!enable && toggle.IsEffectivelyVisible &&
                AutomationProperties.GetName(toggle)==T("节日自动切换","Automatic holiday themes"),"general setting and accessible name");
            if (save) capture(stage+"-settings-"+phase,w);
            await PressDesktopButton(toggle);
            await Wait("live preview",()=>toggle.IsChecked==enable && (Badge().Index!=null)==enable);
            Check(db.Load().HolidayEffects!=enable,"preview does not commit");
            if (!save)
            {
                bool compact=w.ClientSize.Width<740;
                w.RaiseEvent(new KeyEventArgs { RoutedEvent=KeyDownEvent,Key=Key.Escape });
                if (compact)
                {
                    await Wait("back to settings categories",()=>SettingsTarget(w,"page.0")?.IsFocused==true);
                    await PressDesktopButton((Button)SettingsTarget(w,"done")!);
                }
            }
            else await PressDesktopButton(w.GetLogicalDescendants().OfType<Button>()
                .Single(b=>b.IsEffectivelyVisible && b.Content as string == T("保存","Save")));
            await Wait("close",()=>!OwnedWindows.Any());
            await Task.Delay(280);
            bool expected=save?enable:!enable;
            Check(prefs.HolidayEffects==expected && db.Load().HolidayEffects==expected &&
                (Badge().Index!=null)==expected && !Badge().Playing,save?"saved preference":"cancel restores preference");
        }
        void Date(bool holiday)
        {
            now=holiday ? new(2026,12,25,10,0,0) : new(2026,12,23,12,0,0);
            Badge().RefreshDay();
        }
        if (phase=="send")
        {
            var imported=ThemePackage.Read(await ThemePackage.FromFile(testThemeFile!,default)).Theme;
            var arrow=send;
            var editor=input;
            static IBrush? Stroke(Button b) =>
                (b.Content as Viewbox)?.Child is Avalonia.Controls.Shapes.Path icon ? icon.Stroke : null;
            bool Correct(Button b) => b.IsEnabled ? Stroke(b)==navLabel :
                Stroke(b) is ISolidColorBrush disabled && disabled.Color==Color.Parse(Dark?"#FFFFFF":"#45505F");
            input.Text="draft stays here";
            input.Focus(); input.SelectionStart=1; input.SelectionEnd=5;
            foreach (var key in new[]{"floe","christmas",imported.Key})
            {
                dailyPreview=key==imported.Key ? imported : DesktopTheme.Floe;
                holidayPreview=key=="christmas";
                Date(true);
                foreach (bool enabled in new[]{false,true})
                {
                    updating=!enabled;
                    Refresh();
                    await Task.Delay(220);
                    string item=key==imported.Key ? "snowfall" : key;
                    string tag=stage+"-"+item+(enabled?"-enabled":"-disabled");
                    Check(visibleTheme.Key==key && Dark==!zh && send==arrow && send.IsEffectivelyVisible &&
                        send.IsEnabled==enabled && Correct(send) && !stopRun.IsVisible && !ViewingRun,tag+" send");
                    Check(input==editor && input.IsFocused && input.SelectedText=="raft" &&
                        input.Text=="draft stays here" && app.Active==null,tag+" selection and draft");
                    var pt=send.TranslatePoint(new Point(send.Bounds.Width/2,send.Bounds.Height/2),this)!.Value;
                    File.AppendAllText(log,$"CENTER {tag} {(int)pt.X} {(int)pt.Y}\n");
                    capture(tag,this);
                }
            }
            await PressDesktopButton(temporaryEntry);
            await Wait("temporary",()=>temporary?.Editor!=null);
            var session=temporary!;
            var temp=session.Editor!;
            var button=session.Panel!.GetLogicalDescendants().OfType<Button>().Single(b=>b.Tag as string=="up");
            Check(button.IsEnabled && Correct(button) && temp.Text=="draft stays here","temporary send");
            temp.Text="";
            await Task.Delay(180);
            Check(!button.IsEnabled && Correct(button),"temporary disabled");
            capture(stage+"-temporary-disabled",this);
            // Drive the live temporary button through its pending state without a provider.
            using var pending=new CancellationTokenSource();
            session.Request=pending;
            session.Paint!();
            IBrush danger=Dark ? Brushes.Salmon : Brushes.Firebrick;
            Check(button.Tag as string=="stop" && button.IsEnabled && Stroke(button)==danger,
                "temporary stop keeps semantic foreground");
            session.Request=null;
            session.Paint!();
            Check(button.Tag as string=="up" && !button.IsEnabled && Correct(button),"stop back to disabled");
            temp.Text="test";
            Check(button.IsEnabled && Correct(button),"temporary re-enabled");
            DiscardTemporaryChat();
            return;
        }
        if (phase is "installed" or "snowfall")
        {
            await ThemeCases(phase,stage,Check,capture,Date);
            return;
        }
        if (phase=="reopen")
        {
            Check(!prefs.HolidayEffects && Badge() is { Index:null,Replay:null,Scheduled:false },
                "disabled after restart");
            capture(stage+"-off",this);
            await Settings(true,true);
            Check(Badge() is { Index:22,Playing:false,Replay:not null },"already played on prior launch");
            capture(stage+"-restored",this);
            await ThemeCases(phase,stage,Check,capture,Date);
            return;
        }
        Check(prefs.HolidayEffects && Badge() is {Index:null,Replay:null,Playing:false,Scheduled:true} &&
            Badge().Bounds.Size==new Size(52,52),"default on, plain logo and no button on ordinary day");
        var position=Badge().TranslatePoint(new Point(),this);
        capture(stage+"-plain",this);
        await PressDesktopButton(creative);
        await Wait("creative",()=>inCreative && Badge().Scheduled);
        Check(!Badge().IsEffectivelyVisible && Badge().Replay==null,"no creative decoration");
        ReturnFromCreative();
        await Wait("return",()=>HomeVisible);
        prefs.Models.Add(new("demo","Floe Demo","https://example.invalid/v1","test","chat"));
        prefs.Selected="demo";
        LayoutApp();
        await Task.Delay(250);
        await PressDesktopButton(temporaryEntry);
        await Wait("temporary",()=>TemporaryChatActive && Badge().Scheduled);
        Check(!Badge().IsEffectivelyVisible && Badge().Replay==null,"no temporary decoration");
        DiscardTemporaryChat();
        var stored=db.New(T("周会提纲","Team meeting"),"","chat");
        db.Append(stored.Id,new("user",T("周五要讨论哪些事项？","What should we cover on Friday?")));
        db.Append(stored.Id,new("assistant",T("先确认交付日期，再分配下周的工作。","Confirm delivery dates and assign next week’s work.")));
        Select(stored,"");
        await Task.Delay(160);
        Check(Badge().Replay==null && Badge().Scheduled,"saved conversation has independent scene, no welcome icon");
        input.Text=T("补充周三的安排","Include Wednesday’s plan");
        input.Focus(); input.SelectionStart=1; input.SelectionEnd=3;
        async Task Scene(string key,DateTime date)
        {
            now=date;
            Badge().RefreshDay();
            await Wait("scene "+key,()=>Badge().Playing && visibleTheme.Key==key);
            for (int i=1;i<=3;i++)
            {
                await Task.Delay(385);
                capture(stage+"-"+key+"-"+i,this);
            }
            await Wait("settled",()=>!Badge().Playing);
            await Task.Delay(1300);
            for (int i=1;i<=3;i++)
            {
                capture(stage+"-"+key+"-ambient-"+i,this);
                await Task.Delay(360);
            }
            Check(atmosphere.Running && atmosphere.Kind==visibleTheme.Ambient && !atmosphere.IsHitTestVisible,"sustained ambient "+key);
            Check(input.IsFocused && input.SelectionStart==1 && input.SelectionEnd==3 &&
                send.IsEnabled && send.Background==navFill && !OnPage && Badge().Replay==null,"conversation scene "+key);
        }
        await Scene("spring_festival",new(2026,2,17));
        await Scene("mid_autumn",new(2026,9,25));
        await PressDesktopButton(remoteFilter);
        await Wait("center",()=>inCenter);
        await Task.Delay(320);
        capture(stage+"-center",this);
        ReturnToTask();
        await Task.Delay(220);
        Check(selected?.Id==stored.Id && !OnPage && !Badge().Playing && input.SelectionStart==1 && input.SelectionEnd==3,
            "task center and back retain draft");
        prefs.Models.Clear(); prefs.Selected=null;
        Select(null,"");
        db.Delete(stored.Id);
        await Task.Delay(300);
        now=new(2026,4,5,8,0,0);
        Badge().RefreshDay();
        await Task.Delay(160);
        Check(Badge() is { Index:7,Replay:null,Playing:false },"Qingming static");
        Check(!atmosphere.Running && ThemeCatalog.Effect(visibleTheme,"snow")=="none","Qingming never animates");
        capture(stage+"-qingming",this);
        now=new(2026,2,17);
        holidayMotion=false;
        Badge().RefreshDay();
        await Task.Delay(160);
        Check(Badge() is { Index:3,Replay:null,Playing:false },"reduced motion is static");
        capture(stage+"-spring",this);
        holidayMotion=true;
        now=new(2028,5,28);
        Badge().RefreshDay();
        await Wait("dragon boat floats",()=>Badge().Rise < -1);
        Check(Badge().Index==12 && Badge().Angle==0,"floating ornament");
        now=new(2028,6,27);
        Badge().RefreshDay();
        Check(Badge() is {Index:null,Rise:0,Replay:null,Playing:false},"leap month clears floating ornament");
        now=new(2026,12,23,23,59,59,700);
        Badge().RefreshDay();
        Check(Badge().Index==null && Badge().Replay==null,"ordinary day restored");
        int focusLosses=0;
        Deactivated+=(_,_)=>focusLosses++;
        now=now.AddSeconds(1);
        await Wait("midnight timer",()=>Badge() is { Index:21,Playing:true } && Math.Abs(Badge().Angle)>2);
        Check(Badge().TranslatePoint(new Point(),this)==position && Badge().Bounds.Size==new Size(52,52),
            "midnight changes ornament without layout shift");
        capture(stage+"-swing",this);
        for (int i=1;i<=3;i++) { await Task.Delay(430); capture(stage+"-lights-"+i,this); }
        await Wait("stop",()=>!Badge().Playing);
        Check(Badge().Angle==0 && Badge().Replay is { Focusable:false,IsTabStop:false } replay &&
            replay.Bounds.Size==new Size(52,52) && AutomationProperties.GetName(replay)==T("重播节日彩蛋","Replay holiday effect"),
            "rest position and accessible pointer replay");
        capture(stage+"-eve",this);
        await Task.Delay(1220);
        for(int i=1;i<=3;i++) {capture(stage+"-snow-"+i,this);await Task.Delay(410);}
        File.AppendAllText(log,$"SAMPLE {stage} snow kind={atmosphere.Kind} running={atmosphere.Running} visible={atmosphere.IsEffectivelyVisible} deactivations={focusLosses} children={OwnedWindows.Count}\n");
        Check(atmosphere.Running && atmosphere.Kind=="snow","snow beyond three seconds");
        Badge().TestDeactivate();
        Check(!atmosphere.Running && !Badge().Playing,"background suspends animation and snowfall");
        Badge().RefreshDay();
        Check(atmosphere.Running && !Badge().Playing,"foreground resumes snowfall only");
        SetSidebar(true); await Task.Delay(320);
        capture(stage+"-collapsed",this);
        SetSidebar(false); await Task.Delay(300);
        input.Text="draft stays here";
        input.Focus(); input.SelectionStart=1; input.SelectionEnd=5;
        await PressDesktopButton(Badge().Replay!);
        await Wait("replay",()=>Badge().Playing && Math.Abs(Badge().Angle)>2);
        Check(input.IsFocused && input.SelectedText=="raft" && input.Text=="draft stays here","manual replay preserves focus and selection");
        holidayMotion=false;
        Badge().RefreshDay();
        Check(Badge() is { Index:21,Angle:0,Playing:false,Replay:null },"reducing motion stops animation and removes replay");
        Check(!atmosphere.Running,"reduced motion suspends ambient effects");
        holidayMotion=true;
        var utc=new DateTimeOffset(2026,12,24,18,0,0,TimeSpan.Zero);
        void Zone(int offset)
        {
            now=utc.ToOffset(TimeSpan.FromHours(offset)).DateTime;
            Badge().RefreshDay();
        }
        Zone(8);
        await Wait("gift bounce",()=>Badge().Scale>1.03);
        Check(Badge() is { Index:22,Playing:true,Angle:0 },"timezone moves into Christmas");
        Zone(-5);
        Check(Badge() is { Index:21,Playing:false },"timezone reversal no repeat");
        Zone(8);
        await Task.Delay(170);
        Check(Badge() is { Index:22,Playing:false },"return to same local date stays still");
        capture(stage+"-christmas",this);
        await PressDesktopButton(space);
        await Wait("space",()=>inSpace && Badge().Scheduled);
        await Task.Delay(270);
        Check(!atmosphere.Running,"hidden conversation stops drawing");
        capture(stage+"-space",this);
        await PressDesktopButton(creative);
        await Task.Delay(480);
        capture(stage+"-creative",this);
        ReturnFromCreative();
        await Wait("back to files",()=>inSpace);
        ReturnToTask();
        await Wait("reentry",()=>HomeVisible && Badge().Index==22);
        Check(!Badge().Playing && input.Text=="draft stays here","return from space retains draft without replay");
        await Settings(false,false);
        await Settings(false,true);
        Check(input.Text=="draft stays here" && input.SelectedText=="raft" && app.Active==null && app.Pending==null,
            "save keeps selection and never starts task");
    }
}
#endif
