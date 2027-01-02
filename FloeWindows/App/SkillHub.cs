// SPDX-License-Identifier: MPL-2.0
using Avalonia.Automation;
using Floe.Windows.Extensions;

namespace Floe.Windows;

internal sealed partial class Workbench
{
    private async Task SkillHubDialog()
    {
        if (settingsOpen || closing || Exiting) return;
        settingsOpen=true;
        try { await ShowSkillHub(); }
        finally { settingsOpen=false; }
    }

    private async Task ShowSkillHub()
    {
        var window=Dialog("Skill Hub",new Border(),920,700);
        if (Program.Smoke && !ShowActivated) window.ShowActivated=false;
        using var lifetime = new CancellationTokenSource();
        window.Closed+=(_,_)=>lifetime.Cancel();
        var nav=new SettingsNavigation(this,window,"Skill Hub");
        var editor=new ExtensionEditor(this,window,nav);
        static C Mark<C>(C control,string id) where C:Control
        {
            AutomationProperties.SetAutomationId(control,"settings."+id);
            return control;
        }
        Mark(editor.Name,"extensions");
        var sidebar=new StackPanel { Margin=new(12,20), Spacing=6 };
        var title=Text("",21,true);
        var search=Mark(new TextBox { Watermark=T("搜索技能","Search skills") },"hub.search");
        var status=Text("",13);
        var body=new Border();
        var list=new StackPanel { Spacing=12 };
        var online=new StackPanel { Spacing=8 };
        var note=Text(T("可查看 iOS 目录。仅支持 iOS 的技能无法在 Windows 上安装。",
            "Browse the iOS catalog. iOS-only skills cannot be installed on Windows."),13);
        var scroll=new ScrollViewer { Content=body };
        var page=GridOf("*","Auto,*");
        page.Margin=new(18,18,18,0);
        Place(page,new StackPanel { Spacing=10, Margin=new(0,0,0,12), Children={title,search} });
        Place(page,scroll,0,1);
        var footer=GridOf("*,Auto");
        footer.Margin=new(16);
        Place(footer,status);
        var labels=new[]{T("发现","Discover"),T("已安装","Installed"),"MCP"};
        var buttons=new List<Button>();
        int section=0;
        string Query() => search.Text?.Trim() ?? "";
        var noResults=Text(T("没有匹配的技能","No matching skills"),14);
        void Filter()
        {
            var q=Query();
            if (section!=0) { editor.Filter(q); return; }
            var cards=list.Children.Concat(online.Children).Where(c=>c.Tag is string).ToList();
            foreach (var card in cards) card.IsVisible=((string)card.Tag!).Contains(q,StringComparison.OrdinalIgnoreCase);
            noResults.IsVisible=cards.All(c=>!c.IsVisible);
        }
        Button refresh=null!;
        refresh=Mark(ButtonOf(T("查看 iOS 技能目录","Browse iOS catalog"),async () =>
        {
            if (!refresh.IsEnabled || !window.IsVisible) return;
            refresh.IsEnabled=false;
            note.Text=T("正在获取目录…","Loading catalog…");
            using var timeout=CancellationTokenSource.CreateLinkedTokenSource(lifetime.Token);
            timeout.CancelAfter(TimeSpan.FromSeconds(25));
            try
            {
                var items=await SkillHubCatalog.Refresh(timeout.Token);
                if (!window.IsVisible) return;
                online.Children.Clear();
                foreach (var item in items)
                {
                    var row=Group(Text(T(item.Zh,item.En)+" · iOS "+item.Version,15,true),
                        Text(T(item.DescriptionZh,item.DescriptionEn),14));
                    row.Tag=string.Join(" ",item.Zh,item.En,item.DescriptionZh,item.DescriptionEn);
                    online.Children.Add(row);
                }
                Filter();
                note.Text=T($"已验证 {items.Length} 项，仅供查阅。",$"{items.Length} verified listings for reference only.");
            }
            catch (Exception e) when (e is not OutOfMemoryException)
            {
                if (window.IsVisible) note.Text=T("未能获取或验证目录，请重试。","Couldn't load or verify the catalog. Try again.");
            }
            finally { refresh.IsEnabled=true; }
        }),"hub.refresh");
        void Discover()
        {
            list.Children.Clear();
            list.Children.Add(Text(T("Windows 技能随应用更新。获取后点保存，下次智能体任务即可使用。",
                "Windows skills update with Floe. Save to use new skills in the next Agent task."),14));
            list.Children.Add(noResults);
            foreach (var item in WindowsSkillHub.Guides)
            {
                string name=T(item.Zh,item.En), description=T(item.SummaryZh,item.SummaryEn);
                bool installed=editor.HasGuide(item);
                Button view=null!;
                view=Mark(Do(installed ? T("已安装","Installed") : T("查看","View"),() =>
                {
                    var detail=new StackPanel { Margin=new(20), Spacing=14, Children={
                        Text(name,21,true),Text("Windows · Skill Hub",13),Text(description,16,true),
                        Text(T(item.StepsZh,item.StepsEn),15) }};
                    var error=Text("",14);
                    if (!installed) detail.Children.Add(Mark(Do(T("获取","Get"),() =>
                    {
                        if (!window.IsVisible || !nav.InChild || !detail.IsEffectivelyVisible) return;
                        if (!editor.Install(item)) { error.Text=T("请检查技能配置。","Check your skill settings."); return; }
                        nav.CloseChild();
                        Discover();
                        status.Text=T("点保存以启用。","Save to enable.");
                    },true),"hub.get"));
                    detail.Children.Add(error);
                    nav.Push(new ScrollViewer { Content=detail },()=>{ nav.CloseChild(); view.Focus(); },()=>{});
                }),"hub."+item.Id);
                var row=GridOf("*,Auto");
                Place(row,new StackPanel { Margin=new(0,0,10,0), Spacing=4, Children={Text(name,16,true),Text(description,14)} });
                Place(row,view,1);
                var card=Group(row);
                card.Tag=string.Join(" ",item.Id,item.Zh,item.En,item.SummaryZh,item.SummaryEn);
                list.Children.Add(card);
            }
            list.Children.Add(refresh);
            list.Children.Add(note);
            list.Children.Add(online);
            Filter();
        }
        void Show(int index)
        {
            section=index;
            nav.Show(buttons[index],false);
            for(int i=0;i<buttons.Count;i++) NavStyle(buttons[i],new[]{"hub","list","devices"}[i],labels[i],i==index);
            title.Text=labels[index];
            search.Watermark=index==2 ? T("搜索服务器","Search servers") : T("搜索技能","Search skills");
            search.Clear();
            editor.Filter("");
            body.Child=index switch { 0=>list, 1=>editor.Skills, _=>editor.Connectors };
            if (index==0) Discover();
            scroll.Offset=default;
        }
        search.TextChanged+=(_,_)=>{ Filter(); scroll.Offset=default; };
        foreach (string label in labels)
        {
            int index=buttons.Count;
            var button=Mark(Do(label,()=>Show(index)),"hub.tab."+index);
            sidebar.Children.Add(button);
            buttons.Add(button);
        }
        void Save()
        {
            if (!window.IsVisible || nav.InChild) return;
            if (!editor.Prepare(out var enabled,out var disabled,out var error))
            { Show(2); status.Text=error; return; }
            try
            {
                var candidate=prefs.CopyForSettings();
                candidate.Extensions=enabled;
                candidate.PausedExtensions=disabled;
                db.Save(candidate);
                prefs.Extensions=enabled;
                prefs.PausedExtensions=disabled;
                window.Close();
            }
            catch { status.Text=T("未能保存，请重试。","Could not save. Try again."); }
        }
        Place(footer,Row(Do(T("取消","Cancel"),window.Close),Mark(Do(T("保存","Save"),Save,true),"hub.save")),1);
        nav.Mount(new ScrollViewer { Content=sidebar },page,footer,new Border { IsVisible=false },()=>false,()=>{},true);
        Show(0);
        await window.ShowDialog(this);
    }
}
