// SPDX-License-Identifier: MPL-2.0
using Avalonia.Automation;
using Avalonia.Controls.Primitives;
using Avalonia.Input;
using Avalonia.Platform.Storage;

namespace Floe.Windows;

internal sealed partial class Workbench
{
    private Grid stage = new(), conversation = new(), page = new();
    private ContentControl detail = new(), pageHeader = new(), inspector = new();
    private Button pageExpand = new(), space = new();
    private GridSplitter divider = new();
    private bool inSpace, spaceTools;
    private bool inCreative;
    private Button creative=new();
    private (bool Space,bool Tools,CenterPage Center,string? Root,string Query) previous;
    private bool OnPage => inSpace || inCenter || inCreative;
    // Check before changing the selected root, task, or search. Forced closure
    // (e.g. loss of permission) must still be able to tear down the browser.
    private bool BlockPageChange(Action proceed) =>
        blockDocumentExit?.Invoke() == true || CheckTemporaryExit(proceed);

    private Task OpenCreative()
    {
        if (inCreative || closing || Exiting || BlockPageChange(() => _ = OpenCreative())) return Task.CompletedTask;
        previous=(inSpace,spaceTools,centerPage,centerRoot,centerQuery.Text??"");
        BeginPage();
        inCreative=true;
        DisplayCreative();
        LoadThreads();
        return Task.CompletedTask;
    }
    private void DisplayCreative()
    {
        var back=Do(T("返回","Back"),ReturnFromCreative);
        AutomationProperties.SetAutomationId(back,"creative.back");
        var creativeTitle=GridOf("Auto,*");
        Place(creativeTitle,Row(back,Text(T("创意模式","Creative"),16,true)));
        AddRibbon(creativeTitle,1);
        pageHeader.Content=creativeTitle;
        pageHeader.VerticalContentAlignment=VerticalAlignment.Center;
        detail.Content=CreateCreativePanel();
        ResizeStage();
    }
    private void ReturnFromCreative()
    {
        if (!inCreative || creativePane?.BackToLibrary()==true) return;
        BeginPage();
        if (previous.Space) { inSpace=true; SwitchSpace(previous.Tools); }
        else if (previous.Center!=CenterPage.None)
        {
            centerPage=previous.Center; centerRoot=previous.Root; centerQuery.Text=previous.Query;
        }
        else { ReturnToTask(); return; }
        LoadThreads();
    }
    private string? spaceRoot;
    private double inspectorWidth = 340;
    private Action? disposeBrowser;
    private Func<bool>? fileBack;
    private StackPanel centerRows = new(), centerActions = new();
    private TextBox centerQuery = new();
    private WrapPanel centerFilters = new();
    private Grid centerView = new(), centerHeader = new();
    private static ContentControl FillPanel() => new()
    {
        HorizontalContentAlignment = HorizontalAlignment.Stretch,
        VerticalContentAlignment = VerticalAlignment.Stretch
    };

    private void BuildStage()
    {
        stage=Place(shell,GridOf("*,0,0"),1);
        conversation=Place(stage,GridOf("*","52,*"));
        page=Place(stage,GridOf("*","52,*"));
        Grid.SetColumnSpan(page,3);
        AddWash(page);
        var bar=GridOf("Auto,*,Auto");
        pageExpand=Place(bar,IconAction("side",T("显示侧栏","Show sidebar"),() =>
        { SetSidebar(false); return Task.CompletedTask; }));
        pageExpand.IsVisible=collapsed;
        pageHeader=Place(bar,FillPanel(),1);
        pageReturn=Place(bar,new Border(),2);
        Place(page,new Border { Child=bar, Padding=new(16,0), BorderThickness=new(0,0,0,1), BorderBrush=Edge });
        detail=Place(page,FillPanel(),0,1);
        divider=Place(stage,new GridSplitter { Background=Edge,ResizeDirection=GridResizeDirection.Columns,
            ResizeBehavior=GridResizeBehavior.PreviousAndNext,HorizontalAlignment=HorizontalAlignment.Stretch },1);
        inspector=Place(stage,FillPanel(),2);
        divider.DragCompleted+=(_,_)=>{ if (divider.IsVisible) inspectorWidth=stage.ColumnDefinitions[2].ActualWidth; };
        stage.SizeChanged+=(_,_)=>ResizeStage();
        centerView=GridOf("*,Auto","Auto,Auto,*");
        centerView.Margin=new(12,8);
        var barCenter=Place(centerView,GridOf("Auto,*,Auto"));
        Grid.SetColumnSpan(barCenter,2);
        centerQuery=Place(barCenter,new TextBox { Watermark=T("搜索任务或消息","Search tasks or messages"),
            VerticalAlignment=VerticalAlignment.Center,CornerRadius=new(8),Padding=new(9,5),Margin=new(6,0) },1);
        AutomationProperties.SetName(centerQuery,centerQuery.Watermark);
        centerQuery.TextChanged+=(sender,_)=>{ if (sender==centerQuery && inCenter) FilterChanged(); };
        centerFilters=Place(barCenter,new WrapPanel { VerticalAlignment=VerticalAlignment.Center });
        centerActions=Place(barCenter,new StackPanel { Orientation=Orientation.Horizontal,Spacing=4 },2);
        batchBar=Place(centerView,new WrapPanel { IsVisible=false, Margin=new(0,4,0,0) },0,1);
        Grid.SetColumnSpan(batchBar,2);
        centerRows=new StackPanel { Spacing=2 };
        var results=Place(centerView,new ScrollViewer { Content=centerRows, Margin=new(0,8,0,0) },0,2);
        Grid.SetColumnSpan(results,2);
        centerHeader=GridOf("Auto,*");
        AddRibbon(centerHeader,1);
        Place(centerHeader,Single(T("任务中心","Task center"),16,true)).VerticalAlignment=VerticalAlignment.Center;
        barCenter.RowDefinitions=new("Auto,Auto");
        barCenter.SizeChanged+=(_,_) =>
        {
            bool compact=barCenter.Bounds.Width<820 || centerRoot!=null;
            Grid.SetRow(centerFilters,compact?1:0);
            Grid.SetColumnSpan(centerFilters,compact?3:1);
            Grid.SetColumn(centerQuery,compact?0:1);
            Grid.SetColumnSpan(centerQuery,compact?2:1);
            centerFilters.MaxWidth=compact ? barCenter.Bounds.Width : 372;
        };
    }

    private void ResizeStage()
    {
        double width=stage.Bounds.Width;
        bool inspect=(workspaceBrowser!=null || taskBrowser!=null || progressPane!=null) && !OnPage;
        bool split=inspect && taskBrowser==null && width>=760;
        if (notifications != null)
        {
            notifications.Position = OnPage || inspect
                ? Avalonia.Controls.Notifications.NotificationPosition.BottomRight
                : Avalonia.Controls.Notifications.NotificationPosition.TopRight;
            notifications.Margin = OnPage || inspect ? new(0,0,0,60) : new(0,52,0,0);
        }
        page.IsVisible=OnPage;
        inspector.IsVisible=inspect;
        divider.IsVisible=split;
        conversation.IsVisible=!OnPage && (!inspect || split);
        if (!inspect) { inspectorReturn=null; leaveInspector=null; }
        UpdateActiveReturn();
        var columns=stage.ColumnDefinitions;
        columns[0].MinWidth=split?430:0;
        columns[0].Width=inspect && !split ? new GridLength(0) : GridLength.Star;
        columns[1].Width=new GridLength(split?6:0);
        columns[2].MinWidth=0;
        columns[2].MaxWidth=split?Math.Min(520,width-436):double.PositiveInfinity;
        if (split) columns[2].MinWidth=280;
        columns[2].Width=split ? new GridLength(Math.Clamp(inspectorWidth,280,columns[2].MaxWidth)) :
            inspect ? GridLength.Star : new GridLength(0);
    }
    private void CloseFiles()
    {
        CloseProgress();
        disposeBrowser?.Invoke();
        disposeBrowser=null; fileBack=null;
        if (detail.Content==workspaceBrowser) detail.Content=null;
        if (workspaceBrowser!=null) inspector.Content=null;
        workspaceBrowser=null;
        if (stage.ColumnDefinitions.Count==3) ResizeStage();
    }
    private void BeginPage()
    {
        draftMenuVersion++;
        returnToResults = null;
        DiscardTemporaryChat();
        CloseTaskBrowser();
        CloseFiles();
        inCreative=false;
        inSpace=false;
        selection=null;
        centerPage=CenterPage.None;
        centerRoot=null;
        detail.Content=null;
        pageHeader.Content=null;
    }
    private void LeavePage()
    {
        returnToResults = null;
        CloseTaskBrowser();
        CloseFiles();
        inCreative=false;
        inSpace=false;
        selection=null;
        centerPage=CenterPage.None;
        centerRoot=null;
        centerQuery.Text="";
        pageHeader.Content=null; detail.Content=null;
        ResizeStage();
    }
    private void ReturnToTask()
    {
        LeavePage(); LoadThreads(); FocusComposer();
    }
    private void RestorePage()
    {
        if (inCreative) DisplayCreative();
        else if (inSpace) RenderSpace(spaceTools);
        else
        {
            if (workspaceBrowser != null) inspector.Content = workspaceBrowser;
            ResizeStage();
        }
    }
    private void ShowCenter()
    {
        if (detail.Content!=centerView)
        {
            pageHeader.Content=centerHeader;
            detail.Content=centerView;
        }
        ResizeStage();
    }

    private Task ShowSpace(string? root=null)
    {
        if (closing || updating || Exiting || BlockPageChange(() => _ = ShowSpace(root))) return Task.CompletedTask;
        BeginPage();
        inSpace=true;
        spaceRoot=root ?? spaceRoot ?? project;
        SwitchSpace(false);
        LoadThreads();
        return Task.CompletedTask;
    }

    private void SwitchSpace(bool tools, string? target = null)
    {
        if (!inSpace || blockDocumentExit?.Invoke() == true) return;
        if (target != null) spaceRoot = target;
        CloseFiles();
        spaceTools=tools;
        RenderSpace(tools);
    }

    private void RenderSpace(bool tools)
    {
        var header=GridOf("Auto,*,Auto,Auto");
        pageHeader.Content=header;
        var files=Do(T("文件","Files"),()=>SwitchSpace(false),!tools);
        var toolbox=Do(T("工具箱","Toolbox"),()=>SwitchSpace(true),tools);
        AutomationProperties.SetAutomationId(files,"space.files");
        AutomationProperties.SetAutomationId(toolbox,"space.tools");
        var selectedTab=tools?toolbox:files;
        selectedTab.Background=navFill;
        selectedTab.Foreground=navLabel;
        AddRibbon(header,1);
        files.Width=toolbox.Width=84;
        files.Padding=toolbox.Padding=new(4,6);
        var segments=Row(files,toolbox);
        segments.Spacing=0;
        Place(header,Box(segments,PanelColor,3,11)).VerticalAlignment=VerticalAlignment.Center;
        Place(header,Nav("creative",T("画布","Canvas"),OpenCreative),3);
        if (tools)
        {
            var group=GridOf("*","Auto,*");
            group.Margin=new(18,12);
            var filter=Place(group,new TextBox { Watermark=T("查找工具","Find tools"),Width=330,
                HorizontalAlignment=HorizontalAlignment.Left,CornerRadius=new(8) });
            AutomationProperties.SetName(filter,filter.Watermark);
            AutomationProperties.SetAutomationId(filter,"tools.search");
            var items=new StackPanel { Spacing=9 };
            var heading=Text(T("全部工具","All tools"),18,true);
            heading.Margin=new(0,18,0,10);
            var quick=new StackPanel { Spacing=8,Margin=new(0,18,0,0) };
            quick.Children.Add(Text(T("快捷工具","Quick tools"),18,true));
            var cards=new WrapPanel();
            quick.Children.Add(cards);
            var list=new StackPanel { Children={ quick,heading,items } };
            var empty=Caption(T("无匹配结果","No matches"));
            empty.IsVisible=false;
            list.Children.Add(empty);
            var labels=new[] { ("calc",T("计算与换算","Calculator and converter")),
                ("units",T("单位换算","Unit converter")), ("json",T("JSON 格式化","JSON formatter")),
                ("codec",T("文本编码","Text encoding")), ("checkfile",T("文件校验","File checksum")),
                ("qr",T("二维码","QR code")) };
            var descriptions=new[] { T("计算表达式，换算单位","Evaluate and convert units"), "",
                T("格式化、压缩和排序","Format, minify and sort"), T("Base64 与 URL 互转","Base64 and URL encoding"),
                T("核对 SHA-256 摘要","Verify SHA-256 checksums"), T("生成和保存二维码","Create and save QR codes") };
            var groups=new[] { (T("实用工具","Utilities"),new[]{4,2,3,5,0}) };
            var buckets=new List<(TextBlock Label,WrapPanel Rows)>();
            foreach (var (name,indices) in groups)
            {
                var title=Caption(name);
                items.Children.Add(title);
                var rows=new WrapPanel();
                items.Children.Add(rows);
                buckets.Add((title,rows));
                foreach (int index in indices)
                {
                    var (icon,label)=labels[index];
                    var button=Nav(icon,label,()=>OpenToolbox(index));
                    button.CornerRadius=new(8);
                    button.Tag=index;
                    AutomationProperties.SetAutomationId(button,"space."+icon);
                    rows.Children.Add(button);
                }
            }
            foreach (int index in new[]{0,5,2,4})
            {
                var (icon,label)=labels[index];
                var card=ButtonOf(label,()=>OpenToolbox(index));
                Hint(card,label);
                var open=Single(T("打开","Open"),13,true);
                open.Foreground=Accent;
                var cardBody=new StackPanel { Spacing=7 };
                var mark=Glyph(icon);
                mark.HorizontalAlignment=HorizontalAlignment.Left;
                cardBody.Children.Add(mark);
                cardBody.Children.Add(Text(label,14,true));
                var description=Text(descriptions[index],12);
                description.Foreground=Muted;
                cardBody.Children.Add(description);
                cardBody.Children.Add(open);
                card.Content=cardBody;
                card.Background=PanelColor;
                card.BorderBrush=Edge; card.BorderThickness=new(1); card.Margin=new(3);
                card.HorizontalContentAlignment=HorizontalAlignment.Stretch;
                card.VerticalContentAlignment=VerticalAlignment.Top;
                card.Padding=new(14,12); card.CornerRadius=new(11);
                AutomationProperties.SetAutomationId(card,"quick."+icon);
                card.Tag=index;
                cards.Children.Add(card);
            }
            list.SizeChanged+=(_,_) =>
            {
                double width=list.Bounds.Width;
                foreach (var card in cards.Children)
                    card.Width=Math.Max(1,Math.Floor(width/(width>=790?4:2))-7);
                foreach (var bucket in buckets)
                    foreach (var button in bucket.Rows.Children)
                        button.Width=Math.Max(1,Math.Floor(width/(width>=620?2:1))-1);
            };
            filter.TextChanged+=(_,_) =>
            {
                string query=filter.Text?.Trim()??"";
                bool Matches(int index)
                {
                    var (icon,label)=labels[index];
                    return label.Contains(query,StringComparison.OrdinalIgnoreCase) ||
                        icon.Contains(query,StringComparison.OrdinalIgnoreCase) ||
                        descriptions[index].Contains(query,StringComparison.OrdinalIgnoreCase) ||
                        index==0 && (labels[1].Item2.Contains(query,StringComparison.OrdinalIgnoreCase) ||
                                     "units".Contains(query,StringComparison.OrdinalIgnoreCase));
                }
                foreach (var card in cards.Children.OfType<Button>()) card.IsVisible=Matches((int)card.Tag!);
                quick.IsVisible=cards.Children.Any(c=>c.IsVisible);
                foreach (var (title,rows) in buckets)
                {
                    foreach (var child in rows.Children.OfType<Button>())
                    {
                        child.IsVisible=Matches((int)child.Tag!);
                    }
                    title.IsVisible=rows.IsVisible=rows.Children.Any(b=>b.IsVisible);
                }
                empty.IsVisible=!buckets.Any(b=>b.Rows.IsVisible);
            };
            Place(group,new ScrollViewer { Content=list },0,1);
            detail.Content=group;
        }
        else
        {
            var roots=WorkspaceRoots();
            if (spaceRoot==null || !roots.Contains(spaceRoot,WorkspaceFolder.Paths))
                spaceRoot=roots.Contains(project,WorkspaceFolder.Paths)?project:null;
            var labels = db.LocalLabels(roots);
            var options=roots.Select(r=>
            {
                var item=Item(labels[r],()=>
                {
                    if (inSpace && !spaceTools && pageHeader.Content==header)
                        SwitchSpace(false,r);
                    return Task.CompletedTask;
                });
                ToolTip.SetTip(item,r);
                return item;
            }).ToArray();
            var chip=Place(header,Menu(Chip("folder",spaceRoot==null?T("选择工作区","Workspace"):labels[spaceRoot],
                ()=>Task.CompletedTask,230),options),1);
            chip.Margin=new(10,0,0,0);
            chip.IsVisible=options.Length>0;
            AutomationProperties.SetAutomationId(chip,"space.roots");
            var add=Place(header,IconAction("plus",T("添加工作区","Add workspace"),async ()=>
            {
                if (!inSpace || pageHeader.Content != header || blockDocumentExit?.Invoke() == true) return;
                var result=await StorageProvider.OpenFolderPickerAsync(new() { AllowMultiple=false });
                if (!inSpace || pageHeader.Content!=header || blockDocumentExit?.Invoke() == true || result.FirstOrDefault()?.TryGetLocalPath() is not { } path) return;
                if (!WorkspaceFolder.LocalName(path,out var root)) { Notice(T("请选择本地文件夹。","Choose a local folder."),true); return; }
                db.RememberLocalRoot(root); SwitchSpace(false,root); LoadThreads();
            }),2);
            if (workspaceBrowser != null) detail.Content = workspaceBrowser;
            else if (spaceRoot!=null) _=BrowseWorkspace(spaceRoot,true);
            else
            {
                var empty=new StackPanel { Spacing=10,VerticalAlignment=VerticalAlignment.Center, HorizontalAlignment=HorizontalAlignment.Center };
                empty.Children.Add(Text(T("选择工作区","Choose a workspace"),18,true));
                if (roots.Count==0) empty.Children.Add(Text(T("点击 + 添加项目文件夹。","Use + to add a project folder.")));
                detail.Content=empty;
            }
        }
        ResizeStage();
    }
}
