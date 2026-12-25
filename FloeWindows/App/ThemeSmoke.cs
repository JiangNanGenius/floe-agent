// SPDX-License-Identifier: MPL-2.0
#if DEBUG
using Avalonia.Automation;
using Avalonia.Input;
using Avalonia.LogicalTree;
using System.Net;

namespace Floe.Windows;

internal sealed partial class Workbench
{
    private sealed class ThemeResponse(HttpStatusCode status,byte[] data) : HttpMessageHandler
    {
        internal int Requests;
        protected override Task<HttpResponseMessage> SendAsync(HttpRequestMessage message,CancellationToken token)
        {
            if (message.RequestUri?.AbsoluteUri!="https://raw.githubusercontent.com/test/repo/HEAD/floe-theme.json" ||
                message.Headers.Authorization!=null || message.Headers.Contains("Cookie")) throw new InvalidOperationException();
            Requests++;
            return Task.FromResult(new HttpResponseMessage(status) { Content=new ByteArrayContent(data) });
        }
    }

    private async Task ThemeCases(string phase,string stage,Action<bool,string> check, Action<string,Window?> capture,
        Action<bool> festival)
    {
        if (!Program.Smoke || ShowActivated) throw new InvalidOperationException();
        static async Task Wait(string name,Func<bool> test)
        {
            for(int i=0;!test();i++) { if (i>180) throw new TimeoutException(name); await Task.Delay(25); }
        }
        Button? Find(Window w,string name)=>w.GetLogicalDescendants().OfType<Button>()
            .FirstOrDefault(c=>AutomationProperties.GetAutomationId(c)==name && c.IsEffectivelyVisible);
        Task Tap(Window window,string name)=>PressDesktopButton(Find(window,name)??throw new InvalidDataException(name));
        async Task<(Window,Window)> Manage()
        {
            await Tap(this,"sidebar.settings");
            await Wait("settings",()=>OwnedWindows.Count==1);
            var w=OwnedWindows.Single();
            if (!prefs.Chinese) {w.Width=570; w.Height=430;}
            await Task.Delay(280);
            if (w.ClientSize.Width<740)
            {
                await Tap(w,"settings.page.0");
                await Wait("general mounted",()=>Find(w,"settings.dailyTheme") is { } entry &&
                    TopLevel.GetTopLevel(entry)==w && entry.Bounds.Width>0);
            }
            await Tap(w,"settings.dailyTheme");
            await Wait("themes",()=>Find(w,"theme.choose.floe")!=null);
            check(w.OwnedWindows.Count==0,"theme in current settings pane");
            var d=w;
            await Task.Delay(290);
            check(!d.ShowActivated && !w.ShowActivated && Find(d,"theme.choose.floe")!=null &&
                Find(d,"theme.choose.christmas")==null && Find(d,"theme.remove.floe")==null,"no seasonal choices or built-in removal");
            return (w,d);
        }
        async Task Remove(Window w,string key,bool cancel=false)
        {
            var button=Find(w,"theme.remove."+key)??throw new InvalidDataException(key);
            await PressDesktopButton(button);
            await Wait("remove theme confirmation",()=>w.OwnedWindows.Count==1);
            var dialog=w.OwnedWindows.Single();
            check(!dialog.ShowActivated && Find(w,"theme.remove."+key)==button,"only ask before staging theme removal");
            if (cancel) dialog.RaiseEvent(new KeyEventArgs { RoutedEvent=KeyDownEvent,Key=Key.Escape });
            else await PressDesktopButton(dialog.GetLogicalDescendants().OfType<Button>()
                .Single(b=>b.Content as string==T("确认","Confirm")));
            await Wait("remove theme response",()=>w.OwnedWindows.Count==0 &&
                Find(w,"theme.remove."+key)==(cancel?button:null));
            check(db.LocalThemes().Any(p=>p.Theme.Key==key),"installed copy stays until settings save");
        }
        async Task Save(Window w,bool cancel=false)
        {
            await Wait("list closed",()=>!w.OwnedWindows.Any() && Find(w,"settings.dailyTheme")!=null);
            if (cancel)
            {
                w.RaiseEvent(new KeyEventArgs { RoutedEvent=KeyDownEvent,Key=Key.Escape });
                if (Find(w,"settings.done")!=null) await Tap(w,"settings.done");
            }
            else await PressDesktopButton(w.GetLogicalDescendants().OfType<Button>().Single(b=>b.IsEffectivelyVisible &&
                b.Content as string==T("保存","Save")));
            await Wait("settings closed",()=>!OwnedWindows.Any());
            await Task.Delay(420);
        }
        const string id="user:studio.starlit";
        const string snowfall="user:studio.snowfall";
        async Task Ambient(string key)
        {
            var (dialog,chooser)=await Manage();
            var field=chooser.GetLogicalDescendants().OfType<ComboBox>().Single(b=>AutomationProperties.GetAutomationId(b)=="theme.ambient");
            field.BringIntoView(); await Task.Delay(190);
            field.SelectedIndex=Array.IndexOf(ThemeCatalog.Effects,key);
            await Tap(chooser,"theme.done");
            await Save(dialog);
            check(db.Load().AmbientEffects==key && prefs.AmbientEffects==key,"ambience saved "+key);
        }
        if (phase=="snowfall")
        {
            check(visibleTheme is {Key:snowfall,Ambient:"snow",Wind:20,Speed:100,Density:2} &&
                atmosphere.Running && atmosphere.Kind=="snow","snowfall launch offline");
            await Task.Delay(3060);
            for (int i=1;i<=3;i++){ capture(stage+"-snowfall-"+i,this);await Task.Delay(390); }
            await Ambient("none");
            check(!atmosphere.Running && visibleTheme.Key==snowfall,"off keeps theme");
            festival(true);
            check(visibleTheme.Key=="christmas" && !atmosphere.Running,"off wins holiday");
            festival(false);
            await Ambient("petals");
            check(atmosphere.Kind=="petals" && atmosphere.Running,"everyday override");
            festival(true);
            check(atmosphere.Kind=="snow","seasonal default wins manual effect");
            festival(false);
            check(atmosphere.Kind=="petals","everyday override comes back");
            var (s,m)=await Manage();
            await Remove(m,snowfall);
            await Tap(m,"theme.done");
            await Save(s);
            check(prefs.DailyTheme=="floe" && atmosphere.Running,"Floe supports independent effects");
            foreach(var effect in ThemeCatalog.Effects.Skip(2))
            {
                ambientPreview=effect;
                welcomeMark!.RefreshDay();
                await Task.Delay(330);
                check(atmosphere.Running && atmosphere.Kind==effect,"render "+effect);
                capture(stage+"-effect-"+effect,this);
            }
            ambientPreview=null;
            await Ambient("auto");
            check(!atmosphere.Running && !db.LocalThemes().Any(),"Floe defaults to quiet");
            return;
        }
        if (phase=="reopen")
        {
            var pack=await ThemePackage.FromFile(testThemeFile!,CancellationToken.None);
            var examples=Path.GetDirectoryName(Path.GetDirectoryName(testThemeFile!)!)!;
            foreach (var file in new[]{"floe-theme.json","harbor.floeTheme","beacon.floeTheme"})
            {
                var sample=ThemePackage.Read(await ThemePackage.FromFile(Path.Combine(examples,file),default)).Theme;
                check(sample.Key.StartsWith("user:",StringComparison.Ordinal) &&
                    (file!="beacon.floeTheme" || sample.Layers?.Length==4),"load example "+file);
            }
            var response=new ThemeResponse(HttpStatusCode.OK,pack);
            using (var mock=new HttpClient(response))
                check(ThemePackage.Read(await ThemePackage.Fetch(mock,"https://github.com/test/repo",default)).Theme.Key==id &&
                    response.Requests==1,"anonymous bounded public download via synthetic response");
            foreach (var rejected in new[]{new ThemeResponse(HttpStatusCode.Redirect,pack),new ThemeResponse(HttpStatusCode.OK,new byte[262145])})
            {
                using var mock=new HttpClient(rejected);
                try { await ThemePackage.Fetch(mock,"https://github.com/test/repo",default); throw new InvalidOperationException(); }
                catch (InvalidDataException) { check(rejected.Requests==1,"rejected redirect or oversize without follow-up"); }
            }
            var (settings,manager)=await Manage();
            capture(stage+"-choices",manager);
            await Tap(manager,"theme.choose.ocean");
            await Wait("preview tide",()=>visibleTheme.Key=="ocean");
            check(((ToggleSwitch)SettingsTarget(settings,"holiday")!).IsChecked==false,"manual selection suspends current holiday");
            await Save(settings,true);
            check(visibleTheme.Key=="christmas" && prefs.HolidayEffects,"cancel restores automatic");
            festival(false);
            (settings,manager)=await Manage();
            await Tap(manager,"theme.choose.iris");
            await Save(settings);
            check(prefs.DailyTheme=="iris" && prefs.HolidayEffects && visibleTheme.Key=="iris","ordinary day keeps automatic preference");
            capture(stage+"-iris",this);
            festival(true);
            check(visibleTheme.Key=="christmas" && prefs.DailyTheme=="iris","temporary holiday override");
            festival(false);
            check(visibleTheme.Key=="iris","end of holiday restores everyday choice");
            (settings,manager)=await Manage();
            await Tap(manager,"theme.file");
            await Wait("preview",()=>Find(manager,"theme.apply")!=null);
            await Task.Delay(370);
            capture(stage+"-preview",manager);
            check(!db.LocalThemes().Any() && visibleTheme.Key=="iris","preview is not installation");
            await Tap(manager,"theme.cancel");
            await Tap(manager,"theme.file");
            await Wait("retry",()=>Find(manager,"theme.apply")!=null);
            await Tap(manager,"theme.apply");
            await Save(settings);
            check(prefs.HolidayEffects && prefs.DailyTheme==id && visibleTheme is
                { Key:id,Texture:not null,Badge:not null,Layers.Length:8,Compact:true,Outline:true,Glow:true } &&
                db.LocalThemes().Single().Json==System.Text.Encoding.UTF8.GetString(pack),"apply rich package and persist exact offline copy");
            input.Focus();
            await PressDesktopButton(welcomeMark!.Replay!);
            for(int i=1;i<=3;i++) {await Task.Delay(430); capture(stage+"-starlit-"+i,this);}
            check(welcomeMark.Playing && input.IsFocused && compose.CornerRadius.TopLeft==9 &&
                compose.BoxShadow.Count>0,"animated scene, compact corners and focus glow");
            holidayMotion=false;
            welcomeMark.RefreshDay();
            check(!welcomeMark.Playing && welcomeMark.Replay==null && visibleTheme.Key==id,"reduced motion leaves custom theme static");
            return;
        }
        check(visibleTheme.Key==id && prefs.HolidayEffects && Installed.Length==1,"restart uses stored package without source");
        capture(stage+"-offline",this);
        var (owner,window)=await Manage();
        await Tap(window,"theme.file");
        await Wait("replacement",()=>Find(window,"theme.apply")!=null);
        check(Find(window,"theme.apply")?.Content as string==T("替换并应用","Replace and apply"),"explicit replace");
        await Tap(window,"theme.cancel");
        await Task.Delay(330);
        capture(stage+"-remove",window);
        await Remove(window,id,cancel:true);
        await Remove(window,id);
        await Tap(window,"theme.done");
        await Save(owner,true);
        check(visibleTheme.Key==id && db.LocalThemes().Count()==1,"cancel removal retains copy");
        (owner,window)=await Manage();
        await Remove(window,id);
        await Tap(window,"theme.done");
        await Save(owner);
        check(visibleTheme.Key=="floe" && prefs.DailyTheme=="floe" && prefs.HolidayEffects &&
            !db.LocalThemes().Any() && File.Exists(testThemeFile),"remove returns Floe and keeps source");
        (owner,window)=await Manage();
        testThemeFile=Path.GetFullPath(Path.Combine(Path.GetDirectoryName(testThemeFile!)!,"..","snowfall","floe-theme.json"));
        await Tap(window,"theme.file");
        await Wait("snow preview",()=>Find(window,"theme.apply")!=null);
        await Task.Delay(600);
        capture(stage+"-snow-preview",window);
        await Tap(window,"theme.apply");
        await Save(owner);
        check(visibleTheme.Key==snowfall && atmosphere.Running,"snow package active");
    }
}
#endif
