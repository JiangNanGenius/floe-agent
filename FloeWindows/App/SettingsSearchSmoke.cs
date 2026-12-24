// SPDX-License-Identifier: MPL-2.0
#if DEBUG
using Avalonia.Automation;
using Avalonia.Input;
using Avalonia.LogicalTree;
using Avalonia.VisualTree;

namespace Floe.Windows;

internal sealed partial class Workbench
{
    private async Task CheckSettingsSearch(Action<string,Window?> capture)
    {
        if (!Program.Smoke || ShowActivated || app.Active!=null || app.Link!=null || prefs.Models.Count!=0)
            throw new InvalidOperationException("Expected isolated first launch");
        var lang=Environment.GetEnvironmentVariable("FLOE_TEST_SETTINGS_SEARCH");
        prefs.Chinese=lang=="zh";
        prefs.Theme=prefs.Chinese ? "Light":"Dark";
        prefs.Notifications=false;
        Program.ApplyTheme(prefs);
        Width=1150; Height=978;
        LayoutApp();
        void Check(bool ok,string label)
        {
            if (!ok) throw new InvalidDataException(label);
            File.AppendAllText(Path.Combine(db.DirectoryPath,"settings.log"),"PASS "+lang+" "+label+"\n");
        }
        async Task Wait(string label,Func<bool> ready)
        {
            for(int i=0; !ready();i++)
            {
                if(i>130) throw new TimeoutException(label);
                await Task.Delay(25);
            }
            await Task.Delay(140);
        }
        static void Send(Control c,Key key,KeyModifiers m=KeyModifiers.None) =>
            c.RaiseEvent(new KeyEventArgs { RoutedEvent=KeyDownEvent, Key=key, KeyModifiers=m });
        async Task<Window> Open()
        {
            await PressDesktopButton(this.GetLogicalDescendants().OfType<Button>()
                .Single(b=>AutomationProperties.GetAutomationId(b)=="sidebar.settings"));
            await Wait("settings",()=>OwnedWindows.Count==1);
            var modal=OwnedWindows.Single();
            Check(!modal.ShowActivated,"modal does not request foreground");
            return modal;
        }
        input.Text="unsent task"; input.SelectionStart=0; input.SelectionEnd=6;
        await Task.Delay(240);
        var w=await Open();
        TControl Id<TControl>(string id) where TControl:Control =>
            SettingsTarget(w,id) as TControl ?? throw new InvalidDataException("Missing "+id);
        TextBox Search() => Id<TextBox>("find");
        Button Page(int i) => Id<Button>("page."+i);
        string? Title() => Id<TextBlock>("title").Text;
        int Count() => Enumerable.Range(0,6).Count(i=>Page(i).IsVisible);
        async Task Query(string term)
        {
            Send(w,Key.F,KeyModifiers.Control);
            await Wait("Ctrl+F",()=>Search().IsFocused);
            Search().Text=term;
            await Task.Delay(120);
        }
        async Task Choose(string term,int page,string target,bool enter=false)
        {
            await Query(term);
            Check(Page(page).IsEffectivelyVisible,"category visible for "+term);
            if (enter) Send(Search(),Key.Enter);
            else await PressDesktopButton(Page(page));
            await Wait("target "+target,()=>SettingsTarget(w,target)?.IsEffectivelyVisible==true);
            var item=SettingsTarget(w,target)!;
            var pos=item.TranslatePoint(new Point(),w);
            Check(pos is { } pt && pt.Y>=0 && pt.Y+item.Bounds.Height<=w.Bounds.Height+1 &&
                pt.X>=0 && pt.X+item.Bounds.Width<=w.Bounds.Width+1,"in-window target "+target);
        }
        Check(Count()==6 && Title()==T("通用","General"),"fresh profile and six categories");
        capture(lang+"-wide",w);
        w.Width=570; w.Height=430;
        await Task.Delay(320);
        Check(w.Bounds.Width==570 && w.Bounds.Height==430 && Page(5).Bounds.Bottom<=w.Bounds.Height,
            "570x430 minimum window");
        capture(lang+"-compact",w);
        await Choose("web ui",0,"webui",true);
        Check(Id<ToggleSwitch>("webui").IsFocused && app.Web?.Enabled!=true,"WebUI focused without enabling");
        capture(lang+"-web",w);
        await Choose("模型",1,"addModel");
        Check(prefs.Models.Count==0 && !OwnedWindows.Single().OwnedWindows.Any(),"no model is safe, add stays explicit");
        capture(lang+"-no-model",w);
        await PressDesktopButton(Id<Button>("addModel"));
        await Wait("editor",()=>SettingsTarget(w,"modelName")!=null);
        var fields=ModelEditorFields(w);
        fields[0].Text="UnlistedFixture";
        fields[2].Text="DraftMarker";
        await Choose("搜索服务",2,"provider");
        var provider=Id<TextBox>("provider");
        provider.Text="invalid-fixture";
        await Choose("自动检查更新",0,"auto");
        Check(Id<ToggleSwitch>("auto").IsChecked==prefs.AutoCheckUpdates && prefs.LastCheck==0,"no update action");
        await Choose("Device Link",4,"device");
        Check(!app.Installing && app.Web?.Enabled!=true && app.Link==null && !prefs.Bridge,"no connection changes");
        capture(lang+"-device",w);
        await Choose("配对",4,"pair");
        Check(!Id<Expander>("pair").IsExpanded,"pairing disclosure stays closed");
        await Choose("MCP",3,"extensions");
        Check(Id<TextBox>("extensions").IsFocused,"existing extension editor targeted");
        await Choose("数据与存储",5,"title");
        Check(Title()==T("数据与存储","Data and storage"),"storage located internally");
        capture(lang+"-storage",w);
        await Choose("archive",5,"archive");
        Check(!OnPage && w.IsVisible,"archive button not invoked");
        await Query("startup");
        Check(Count()==0 && Id<TextBlock>("empty").IsVisible,"disabled startup not indexed");
        await Query("UnlistedFixture");
        Check(Count()==0 && Id<TextBlock>("empty").IsVisible,"unsaved model name excluded");
        Send(Search(),Key.Enter);
        Check(Title()==T("数据与存储","Data and storage"),"no result preserves right pane");
        capture(lang+"-empty",w);
        Send(Search(),Key.Escape);
        await Wait("Esc search",()=>Search().Text=="" && Count()==6);
        Check(w.IsVisible,"Escape clears without closing");
        await Query("Web");
        Send(Search(),Key.Down);
        await Wait("Down",()=>Page(0).IsFocused);
        Send(Page(0),Key.Down);
        await Wait("Down match",()=>Page(2).IsFocused);
        Send(Page(2),Key.Enter);
        await Wait("Web search",()=>SettingsTarget(w,"provider")==provider);
        Check(provider.Text=="invalid-fixture" && prefs.SearchEndpoint=="","unsaved provider retained");
        await Query("invalid-fixture");
        Check(Count()==0,"provider value not indexed");
        await Choose("model id",1,"modelID",true);
        Check(fields[2].IsFocused && fields[0].Text=="UnlistedFixture" && fields[2].Text=="DraftMarker"
            && fields[3].PasswordChar!='\0',"editor preserved and key masked");
        capture(lang+"-editor",w);
        await Query("API key");
        await PressDesktopButton(Page(1));
        Check(fields[3].PasswordChar!='\0' && prefs.Models.Count==0,"no key disclosure or model save");
        await PressDesktopButton((Button)Search().InnerRightContent!);
        await Wait("clear",()=>Count()==6 && string.IsNullOrEmpty(Search().Text));
        Check(fields[2].Text=="DraftMarker","clear does not discard editor");
        Send(w,Key.Escape);
        await Wait("editor cancel",()=>SettingsTarget(w,"addModel")!=null);
        Check(w.IsVisible && prefs.Models.Count==0,"original model cancellation");
        await PressDesktopButton(Page(0));
        await PressDesktopButton(w.GetLogicalDescendants().OfType<Button>()
            .Single(b=>b.Content as string==T("保存","Save")));
        await Wait("original validation",()=>provider.IsFocused);
        Check(provider.Text=="invalid-fixture" && prefs.SearchEndpoint=="","original invalid-setting routing");
        Send(w,Key.Escape);
        await Wait("return to draft",()=>OwnedWindows.Count==0);
        Check(input.Text=="unsent task" && input.SelectedText=="unsent" && app.Active==null &&
            prefs.Models.Count==0 && prefs.SearchEndpoint=="","chat text and selection preserved");
        prefs.Models.Add(new("local","SyntheticPrivateName","https://private-host.invalid","UniqueProfileID","chat"));
        prefs.SearchEndpoint="https://fixture-private.invalid";
        db.Save(prefs);
        db.RememberLocalRoot(Directory.CreateDirectory(Path.Combine(db.DirectoryPath,"NeverIndexedProject")).FullName);
        var snapshot=System.Text.Json.JsonSerializer.Serialize(db.Load());
        w=await Open();
        foreach (var term in new[]{"SyntheticPrivateName","private-host","UniqueProfileID","fixture-private","NeverIndexedProject"})
        {
            await Query(term);
            Check(Count()==0,"stored-value exclusion");
        }
        await Choose("模型供应商",1,"title");
        capture(lang+"-saved-list",w);
        Check(Title()==T("模型供应商","Model providers") && !Id<TextBox>("modelName").IsEffectivelyVisible &&
              Id<Button>("addModel").IsEffectivelyVisible && ModelEditorFields(w).All(f=>!f.IsEffectivelyVisible),
              "provider list shown without editing a profile");
        w.Close();
        await Wait("done",()=>OwnedWindows.Count==0);
        Check(snapshot==System.Text.Json.JsonSerializer.Serialize(db.Load()),"saved settings remain identical");
    }
}
#endif
