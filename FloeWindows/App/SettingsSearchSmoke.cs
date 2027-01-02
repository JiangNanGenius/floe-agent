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
        int Count() => Enumerable.Range(0,8).Count(i=>Page(i).IsVisible);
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
        Check(Count()==8 && Title()==T("通用","General"),"fresh profile and eight categories");
        capture(lang+"-wide",w);
        await SettingsDialog();
        Check(OwnedWindows.Count==1 && OwnedWindows.Single()==w,"second request reuses one owner");
        await PressDesktopButton(Page(4));
        var mcp=Id<TextBox>("extensions");
        mcp.Text="UnsavedScope";
        await PressDesktopButton(Page(4));
        Check(mcp==SettingsTarget(w,"extensions") && mcp.Text=="UnsavedScope","same category retains live controls");
        capture(lang+"-connectors-wide",w);
        await PressDesktopButton(Page(3));
        Check(SettingsTarget(w,"extensions")==null && Id<Button>("addSkill").IsEffectivelyVisible,
            "skills and connectors are separate categories");
        capture(lang+"-skills-wide",w);
        await PressDesktopButton(Page(4));
        Check(mcp==SettingsTarget(w,"extensions") && mcp.Text=="UnsavedScope","connector draft survives skill navigation");
        await PressDesktopButton(Page(0));
        await PressDesktopButton(Id<Button>("dailyTheme"));
        Button? ThemeAction(string id)=>w.GetLogicalDescendants().OfType<Button>().FirstOrDefault(
            b=>AutomationProperties.GetAutomationId(b)=="theme."+id && b.IsEffectivelyVisible);
        await Wait("inline theme",()=>ThemeAction("github")!=null);
        Check(!w.OwnedWindows.Any() && Page(0).IsEffectivelyVisible,"theme list shares settings and sidebar");
        capture(lang+"-theme-wide",w);
        await PressDesktopButton(ThemeAction("github")!);
        await Wait("address entry",()=>ThemeAction("fetch")!=null);
        Send(w,Key.Escape);
        await Wait("address to list",()=>ThemeAction("github")!=null);
        Check(w.IsVisible && !w.OwnedWindows.Any(),"one Escape closes only import");
        Send(w,Key.Escape);
        await Wait("back to theme entry",()=>Id<Button>("dailyTheme").IsFocused);
        Check(ThemeAction("github")==null && w.IsVisible,"theme returns to general");
        w.Close();
        await Wait("close baseline",()=>OwnedWindows.Count==0);
        Check(input.Text=="unsent task" && input.SelectedText=="unsent","settings cancel returns selection");
        foreach (var (start,end) in new[] { (6,0), (0,6) })
        {
            var editor=input;
            var returning=SettingsDialog();
            await Wait("reopen settings",()=>OwnedWindows.Count==1);
            OwnedWindows.Single().Close();
            await returning;
            editor.SelectionStart=start;
            editor.SelectionEnd=end;
            await Dispatcher.UIThread.InvokeAsync(()=>{},DispatcherPriority.Background);
            Check(input==editor && input.Text=="unsent task" && input.SelectionStart==start &&
                input.SelectionEnd==end,"later selection wins on settings return "+start+"-"+end);
        }
        w=await Open();
        w.Width=570; w.Height=430;
        await Task.Delay(320);
        Check(w.Bounds.Width==570 && w.Bounds.Height==430 && Page(6).Bounds.Bottom<=w.Bounds.Height,
            "570x430 minimum window");
        Check(Page(0).IsEffectivelyVisible && !Id<TextBlock>("title").IsEffectivelyVisible,"narrow categories first");
        var lastCategory = Page(6);
        var viewport = lastCategory.GetVisualAncestors().OfType<ScrollViewer>().First();
        Check(lastCategory.TranslatePoint(default, viewport) is { } position && position.Y >= 0 &&
            position.Y + lastCategory.Bounds.Height <= viewport.Bounds.Height && lastCategory.Bounds.Height >= 40,
            "storage visible above Done without scrolling");
        capture(lang+"-compact",w);
        await PressDesktopButton(Page(0));
        await Wait("general detail",()=>!Page(0).IsEffectivelyVisible && Id<Button>("back").IsEffectivelyVisible);
        capture(lang+"-compact-general",w);
        var appearance=Id<ComboBox>("theme");
        appearance.Focus();
        appearance.IsDropDownOpen=true;
        await Wait("appearance popup",()=>appearance.IsDropDownOpen);
        Send(appearance,Key.Escape);
        await Wait("close popup",()=>!appearance.IsDropDownOpen);
        Check(Id<Button>("back").IsEffectivelyVisible && !Page(0).IsEffectivelyVisible,"dismiss only popup");
        await PressDesktopButton(Id<Button>("dailyTheme"));
        await Wait("theme compact",()=>ThemeAction("github")!=null);
        Check(!w.OwnedWindows.Any(),"compact theme stays in current panel");
        capture(lang+"-theme-compact",w);
        await PressDesktopButton(Id<Button>("back"));
        await Wait("general",()=>Id<Button>("dailyTheme").IsEffectivelyVisible);
        await PressDesktopButton(Id<Button>("back"));
        await Wait("categories",()=>Page(0).IsFocused);
        await Choose("Skill Hub",3,"addSkill",true);
        Check(Id<Button>("addSkill").IsFocused && SettingsTarget(w,"extensions")==null,"skill search points to local skill");
        await PressDesktopButton(Id<Button>("addSkill"));
        Check(!w.OwnedWindows.Any() && Id<Button>("addSkill").IsEffectivelyVisible && SettingsTarget(w,"extensions")==null && prefs.Extensions==ExtensionDraft.Empty,
            "cancelled skill picker stays in draft");
        capture(lang+"-skills-compact",w);
        Send(w,Key.Escape);
        await Wait("skill back",()=>Page(3).IsFocused);
        Check(Search().Text=="Skill Hub" && Count()==1,"back retains query and category focus");
        Send(Page(3),Key.Escape);
        await Wait("clear from category",()=>Search().IsFocused && Count()==8);
        Check(w.IsVisible && !Id<TextBlock>("title").IsEffectivelyVisible,"Escape clears only category search");
        await Choose("web ui",0,"webui",true);
        Check(Id<ToggleSwitch>("webui").IsFocused && app.Web?.Enabled!=true,"WebUI focused without enabling");
        capture(lang+"-web",w);
        await Choose(T("管理员","Administrator"),7,"windowsAccess",true);
        Check(Id<TextBlock>("windowsAccess").Text == (WindowsAccess.IsAdministrator() switch
        {
            true => T("Floe 正以管理员权限运行。","Floe is running as administrator."),
            false => T("Floe 正以普通权限运行。","Floe is running with standard permissions."),
            null => T("无法确认当前 Windows 权限。","Unable to check Windows permissions.")
        }) && !w.OwnedWindows.Any(),"Windows permission lookup does not request elevation");
        capture(lang+"-windows-access",w);
        await Choose("模型",1,"addModel");
        Check(prefs.Models.Count==0 && !OwnedWindows.Single().OwnedWindows.Any(),"no model is safe, add stays explicit");
        capture(lang+"-no-model",w);
        await PressDesktopButton(Id<Button>("addModel"));
        await Wait("editor",()=>SettingsTarget(w,"modelName")!=null);
        var fields=ModelEditorFields(w);
        fields[0].Text="UnlistedFixture";
        fields[2].Text="DraftMarker";
        await PressDesktopButton(Id<Button>("providerSearch"));
        await Wait("provider results",()=>Id<TextBox>("providerQuery").IsEffectivelyVisible);
        using (var pointer=new Pointer(Avalonia.Input.Pointer.GetNextFreeId(),PointerType.Mouse,true))
        {
            var area=Id<TextBlock>("title");
            area.BringIntoView();
            await Task.Delay(180);
            var point=area.TranslatePoint(new Rect(area.Bounds.Size).Center,w)!.Value;
            var press=new PointerPressedEventArgs(area,pointer,w,point,1,
                new PointerPointProperties(RawInputModifiers.LeftMouseButton,PointerUpdateKind.LeftButtonPressed),KeyModifiers.None);
            area.RaiseEvent(press);
            Check(press.Handled && !Id<TextBox>("providerQuery").IsEffectivelyVisible && fields[2].Text=="DraftMarker",
                "outside press only closes results without resetting editor");
        }
        await Choose("搜索服务",2,"provider");
        var provider=Id<TextBox>("provider");
        provider.Text="invalid-fixture";
        await Choose("自动检查更新",0,"auto");
        Check(Id<ToggleSwitch>("auto").IsChecked==prefs.AutoCheckUpdates && prefs.LastCheck==0,"no update action");
        await Choose("Device Link",5,"device");
        Check(!app.Installing && app.Web?.Enabled!=true && app.Link==null && !prefs.Bridge,"no connection changes");
        capture(lang+"-device",w);
        await Choose("配对",5,"pair");
        Check(!Id<Expander>("pair").IsExpanded,"pairing disclosure stays closed");
        await Choose("MCP",4,"extensions");
        Check(Id<TextBox>("extensions").IsFocused,"existing extension editor targeted");
        await Choose("数据与存储",6,"title");
        Check(Title()==T("数据与存储","Data and storage"),"storage located internally");
        capture(lang+"-storage",w);
        await Choose("archive",6,"archive");
        Check(!OnPage && w.IsVisible,"archive button not invoked");
        await Query("startup");
        Check(Count()==0 && Id<TextBlock>("empty").IsVisible,"disabled startup not indexed");
        await Query("UnlistedFixture");
        Check(Count()==0 && Id<TextBlock>("empty").IsVisible,"unsaved model name excluded");
        Send(Search(),Key.Enter);
        Check(Title()==T("数据与存储","Data and storage"),"no result preserves right pane");
        capture(lang+"-empty",w);
        Send(Search(),Key.Escape);
        await Wait("Esc search",()=>Search().Text=="" && Count()==8);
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
        Send(w,Key.F,KeyModifiers.Control);
        await Wait("return to category search",()=>Search().IsFocused);
        await PressDesktopButton((Button)Search().InnerRightContent!);
        await Wait("clear",()=>Count()==8 && string.IsNullOrEmpty(Search().Text));
        Check(fields[2].Text=="DraftMarker","clear does not discard editor");
        await PressDesktopButton(Page(1));
        await Wait("reopened editor",()=>fields[2].IsEffectivelyVisible);
        Check(fields[2].Text=="DraftMarker","return to unsaved editor from categories");
        Send(w,Key.Escape);
        await Wait("editor cancel",()=>Id<Button>("addModel").IsEffectivelyVisible);
        Check(w.IsVisible && prefs.Models.Count==0,"original model cancellation");
        Send(w,Key.Escape);
        await Wait("back from model list",()=>Page(1).IsFocused);
        await PressDesktopButton(Page(0));
        await PressDesktopButton(w.GetLogicalDescendants().OfType<Button>()
            .Single(b=>b.Content as string==T("保存","Save")));
        await Wait("original validation",()=>provider.IsFocused);
        Check(provider.Text=="invalid-fixture" && prefs.SearchEndpoint=="","original invalid-setting routing");
        Send(w,Key.Escape);
        await Wait("return from validation",()=>Page(2).IsFocused);
        await PressDesktopButton(Id<Button>("done"));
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
        Check(AvailableSize(new PixelRect(0,0,1920,1040),2)==(936,464) &&
            AvailableSize(new PixelRect(1920,0,2560,1400),1.5)==(1682,877),"monitor work area at 150 and 200 percent");
        await PressDesktopButton(this.GetLogicalDescendants().OfType<Button>()
            .Single(b=>AutomationProperties.GetAutomationId(b)=="sidebar.skillhub"));
        await Wait("hub",()=>OwnedWindows.Count==1);
        w=OwnedWindows.Single();
        await Wait("hub cards",()=>SettingsTarget(w,"hub.project-start")?.Bounds.Width>0);
        capture(lang+"-hub",w);
        Id<TextBox>("hub.search").Text="project-start";
        await Wait("search",()=>!Id<Button>("hub.meetings").IsVisible || !Id<Button>("hub.meetings").IsEffectivelyVisible);
        await PressDesktopButton(Id<Button>("hub.project-start"));
        await Wait("detail",()=>SettingsTarget(w,"hub.get")?.Bounds.Width>0);
        await PressDesktopButton(Id<Button>("hub.get"));
        await Wait("get",()=>SettingsTarget(w,"hub.get")==null);
        await PressDesktopButton(Id<Button>("hub.tab.1"));
        await Wait("installed",()=>SettingsTarget(w,"skills.on.0.toggle")?.Bounds.Width>0);
        await PressDesktopButton(Id<Button>("skills.on.0.toggle"));
        await Wait("disabled",()=>SettingsTarget(w,"skills.off.0.toggle")?.Bounds.Width>0);
        await PressDesktopButton(Id<Button>("skills.off.0.toggle"));
        await PressDesktopButton(Id<Button>("hub.tab.2"));
        await Wait("MCP",()=>SettingsTarget(w,"addServer")?.Bounds.Width>0);
        Id<TextBox>("extensions").Text="Docs";
        Id<TextBox>("mcpURL").Text="https://example.invalid/mcp";
        await PressDesktopButton(Id<Button>("addServer"));
        await Wait("new MCP",()=>SettingsTarget(w,"mcp.on.0.toggle")?.Bounds.Width>0);
        w.Width=490;
        await Task.Delay(320);
        capture(lang+"-hub-compact",w);
        await PressDesktopButton(Id<Button>("mcp.on.0.toggle"));
        await PressDesktopButton(Id<Button>("hub.save"));
        await Wait("save",()=>OwnedWindows.Count==0);
        var stored=db.Load();
        Check(stored.Extensions.Contains("win-project-start") && stored.PausedExtensions.Contains("example.invalid") &&
            !stored.Extensions.Contains("example.invalid"),"hub search, install, toggle and MCP save");
        await using var service=new Extensions.ExtensionService(db.DirectoryPath,(_,_)=>throw new InvalidOperationException());
        await service.ConfigureAsync(stored.Extensions,default);
        var markdown=await service.ExecuteAsync("skill.read",new() { ["skill"]="win-project-start" },"agent",default);
        Check(markdown.Contains("启动") && markdown.Contains("project"),"installed Windows skill available to Agent");
        foreach(var guide in Extensions.WindowsSkillHub.Guides) ExtensionDraft.CheckSkill(guide.Reference);
        if (Environment.GetEnvironmentVariable("FLOE_TEST_SIGNED_CATALOG") is string path)
        {
            var bytes=File.ReadAllBytes(path+".json");
            var sig=File.ReadAllBytes(path+".sig");
            Check(SkillHubCatalog.Verify(bytes,sig).Length>0,"signed iOS catalog");
            bytes[0]^=1;
            try { SkillHubCatalog.Verify(bytes,sig); throw new InvalidOperationException("Accepted modified catalog"); }
            catch (InvalidDataException) { Check(true,"modified catalog rejected"); }
        }
    }
}
#endif
