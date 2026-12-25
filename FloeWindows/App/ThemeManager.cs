// SPDX-License-Identifier: MPL-2.0
using Avalonia.Automation;
using Avalonia.Input;
using Avalonia.Platform.Storage;
using System.Diagnostics;

namespace Floe.Windows;

internal sealed partial class Workbench
{
    private Control Swatches(DesktopTheme theme)
    {
        var chips=Row();
        chips.Spacing=3;
        foreach (var color in new[]{ Dark ? theme.Dark : theme.Light,theme.Primary,theme.Secondary })
            chips.Children.Add(new Border { Width=12,Height=12,CornerRadius=new(6),Background=new SolidColorBrush(color) });
        return chips;
    }

    private sealed class ThemeEdit(Workbench app,Window settings,SettingsNavigation navigation)
    {
        private readonly Dictionary<string,ThemePackage> packages=app.Installed.ToDictionary(p=>p.Theme.Key);
        internal readonly Dictionary<string,ThemePackage?> Changes=[];
        internal readonly ToggleSwitch Automatic=Switch(app.prefs.HolidayEffects);
        internal readonly Button Entry=app.ButtonOf("",()=>Task.CompletedTask);
        internal DesktopTheme Choice=app.DailyTheme;
        internal int Revision;
        internal string Ambient=ThemeCatalog.Effects.Contains(app.prefs.AmbientEffects)?app.prefs.AmbientEffects:"auto";
        private string T(string zh,string en)=>app.T(zh,en);
        private string Label(DesktopTheme item)=>item.Name(app.prefs.Chinese);

        internal void Bind()
        {
            AutomationProperties.SetAutomationId(Entry,"settings.dailyTheme");
            AutomationProperties.SetAutomationId(Automatic,"settings.holiday");
            Automatic.IsCheckedChanged+=(_,_)=>Preview();
            Entry.Click+= (_,_)=>
            {
                if (!Entry.IsEffectivelyVisible || !settings.IsVisible || settings.OwnedWindows.Count!=0 || navigation.InChild) return;
                try { Open(); }
                catch (Exception ex) when (ex is not OutOfMemoryException)
                { app.Notice(T("主题暂时不可用。","Themes are unavailable."),true); }
            };
            app.FollowChrome(Entry,Refresh);
            Refresh();
        }

        private void Refresh()
        {
            var item=app.visibleTheme;
            var label=app.Single(Label(item),14);
            label.MaxWidth=135;
            Entry.Content=Row(app.Swatches(item),label,app.Glyph("more",app.Muted,14));
            Hint(Entry,T("主题","Theme")+" · "+Label(item));
        }

        private void Preview()
        {
            app.ambientPreview=Ambient;
            app.dailyPreview=Choice;
            app.holidayPreview=Automatic.IsChecked==true;
            app.welcomeMark?.RefreshDay();
            Refresh();
        }

        private void Choose(DesktopTheme item)
        {
            if (item.Holiday!=null) return;
            Choice=item;
            if (app.visibleTheme.Holiday!=null) Automatic.IsChecked=false;
            Preview();
        }

        internal void Save(Preferences candidate)
        {
            app.db.SaveThemes(candidate,Changes);
            app.localThemes=packages.Values.ToArray();
        }

        private void Open()
        {
            var body=GridOf("*","Auto,*,Auto");
            var dialog=settings;
            void Close()
            {
                navigation.CloseChild();
                if (Entry.IsEffectivelyVisible && dialog.IsVisible) Entry.Focus();
            }
            var header=Place(body,GridOf("Auto,*"));
            header.Height=52;
            var titleArt=Place(body,GridOf("Auto,*"));
            var wash=Place(titleArt,new SceneWash());
            Grid.SetColumnSpan(wash,2);
            app.FollowChrome(wash,()=>wash.Show(app.visibleTheme,app.Dark));
            titleArt.Height=52;
            header.ZIndex=1;
            var caption=Place(header,app.Single(T("日常主题","Everyday theme"),17,true));
            caption.Margin=new(20,0);
            Place(titleArt,new Border {Width=186});
            app.AddRibbon(titleArt,1);
            var list=new StackPanel { Spacing=7,Margin=new(17,10) };
            var scroll=Place(body,new ScrollViewer {Content=list},0,1);
            var footer=Place(body,new WrapPanel { Margin=new(14,8,14,14) },0,2);
            var timer=new DispatcherTimer { Interval=TimeSpan.FromMilliseconds(16) };
            CancellationTokenSource? loading=null;
            bool open=true, inList=true;
            int generation=0;
            Atmosphere? weather=null;
            void PreviewMotion()
            {
                if (weather==null) return;
                if ((dialog.IsActive || Program.Smoke) && app.welcomeMark?.MotionAllowed()==true &&
                    weather.Tag is DesktopTheme current) weather.Play(current,"auto",app.Dark);
                else weather.Pause();
            }
            void Resume(object? sender, EventArgs e)=>PreviewMotion();
            void Pause(object? sender, EventArgs e)=>weather?.Pause();
            string? result=null;
            void Cancel()
            {
                var active=loading;
                loading=null;
                active?.Cancel();
                timer.Stop();
            }
            void Reset(bool home)
            {
                Cancel();
                generation++;
                titleArt.IsVisible=home;
                weather?.Pause();
                weather=null;
                inList=home;
                list.Children.Clear(); footer.Children.Clear();
                scroll.Offset=default;
            }
            Button Action(string id,string title,Action action,bool primary=false)
            {
                int expected=generation;
                var button=app.Do(title,()=>{ if (open && generation==expected) action(); },primary);
                AutomationProperties.SetAutomationId(button,"theme."+id);
                if (primary) { button.Background=app.navFill; button.Foreground=app.navLabel; }
                return button;
            }
            void Back()
            {
                if (inList) Close();
                else Browse();
            }
            void Browse()
            {
                Reset(true);
                caption.Text=T("日常主题","Everyday theme");
                var season=app.Text("",13,true);
                season.Foreground=app.navInk;
                app.FollowChrome(season,()=>
                {
                    season.IsVisible=app.visibleTheme.Holiday!=null;
                    season.Text=T("正在显示 · ","Showing · ")+Label(app.visibleTheme);
                });
                list.Children.Add(season);
                var ambiance=new ComboBox
                {
                    ItemsSource=app.prefs.Chinese
                        ? new[]{"随主题","关闭","飘雪","花瓣","落叶","流萤","彩纸","烟花","流星","爱心"}
                        : new[]{"Follow theme","Off","Snow","Petals","Leaves","Fireflies","Confetti","Fireworks","Meteors","Hearts"},
                    SelectedIndex=Array.IndexOf(ThemeCatalog.Effects,Ambient),
                    MinWidth=130
                };
                int step=generation;
                AutomationProperties.SetAutomationId(ambiance,"theme.ambient");
                ambiance.SelectionChanged+=(_,_)=>
                {
                    if (!open || step!=generation || ambiance.SelectedIndex<0) return;
                    Ambient=ThemeCatalog.Effects[ambiance.SelectedIndex];
                    Revision++;
                    Preview();
                };
                list.Children.Add(app.Field(T("氛围特效","Ambient effects"),ambiance));
                if (result!=null) list.Children.Add(app.Text(result,13));
                result=null;
                foreach (var item in ThemeCatalog.BuiltIn.Value.Daily.Concat(packages.Values.Select(p=>p.Theme)))
                {
                    bool chosen=item.Key==Choice.Key;
                    var line=GridOf("*,Auto");
                    var select=Place(line,Action("choose."+item.Key,Label(item),()=>
                    {
                        if (!inList) return;
                        Choose(item); Close();
                    }));
                    Hint(select,Label(item)+(chosen?T("，已选"," (selected)"):""));
                    select.HorizontalAlignment=select.HorizontalContentAlignment=HorizontalAlignment.Stretch;
                    select.Background=chosen?app.navSelected:app.GroupColor;
                    var row=GridOf("Auto,*,Auto");
                    Place(row,app.Swatches(item));
                    Place(row,app.Single(Label(item),14,chosen),1).Margin=new(10,0);
                    var art=Place(row,new ThemeRibbon {Width=140},2);
                    art.Set(item);
                    row.SizeChanged+=(_,_)=>art.Width=Math.Clamp(row.Bounds.Width-165,0,140);
                    if (chosen) Place(row,app.Text("✓",16,true),2).HorizontalAlignment=HorizontalAlignment.Center;
                    select.Content=row;
                    if (packages.TryGetValue(item.Key,out var package))
                    {
                        Button remove=null!;
                        bool Current() => open && inList && step==generation && navigation.InChild &&
                            dialog.IsVisible && !app.Exiting && remove.IsEffectivelyVisible &&
                            TopLevel.GetTopLevel(remove)==dialog && packages.TryGetValue(item.Key,out var current) &&
                            ReferenceEquals(current,package);
                        remove=Place(line,app.ButtonOf(T("移除","Remove"),async ()=>
                        {
                            if (!Current() || dialog.OwnedWindows.Count!=0) return;
                            var confirmed=await app.ConfirmIn(dialog,T(
                                $"移除主题“{Label(item)}”？保存设置后生效，原文件会保留。",
                                $"Remove “{Label(item)}” when you save settings? The original file will be kept."),focusCancel:true);
                            if (!Current()) return;
                            if (!confirmed) { remove.Focus(); return; }
                            if (!packages.Remove(item.Key)) return;
                            Changes[item.Key]=null;
                            Revision++;
                            if (Choice.Key==item.Key) { Choice=DesktopTheme.Floe; Preview(); }
                            Browse();
                        }),1);
                        AutomationProperties.SetAutomationId(remove,"theme.remove."+item.Key);
                        Hint(remove,T("移除 ","Remove ")+Label(item));
                    }
                    list.Children.Add(line);
                    if (chosen) Dispatcher.UIThread.Post(()=>
                    {
                        if (open && step==generation) line.BringIntoView();
                    },DispatcherPriority.Loaded);
                }
                footer.Children.Add(Action("file",T("导入主题包","Import theme"),()=>_=Import(null)));
                footer.Children.Add(Action("github",T("从 GitHub 导入","Import from GitHub"),Address));
                footer.Children.Add(Action("done",T("完成","Done"),Close));
            }
            void Address()
            {
                Reset(false);
                caption.Text=T("从 GitHub 导入","Import from GitHub");
                var edit=new TextBox { Watermark="https://github.com/owner/repo",MaxLength=2048 };
                AutomationProperties.SetName(edit,T("公开 GitHub 地址","Public GitHub URL"));
                list.Children.Add(edit);
                var preview=Action("fetch",T("预览","Preview"),()=>_=Import(edit.Text??""),true);
                footer.Children.Add(preview);
                footer.Children.Add(Action("cancel",T("取消","Cancel"),Back));
                edit.Focus();
            }
            async Task Import(string? address)
            {
                Reset(false);
                caption.Text=T("预览","Preview");
                footer.Children.Add(Action("cancel",T("取消","Cancel"),Back));
                using var operation=loading=new CancellationTokenSource();
                bool Active()=>open && operation==loading && !operation.IsCancellationRequested;
                try
                {
                    string source;
                    byte[] data;
                    if (address==null)
                    {
                        string? file;
#if DEBUG
                        if (Program.Smoke) file=app.testThemeFile;
                        else
#endif
                        {
                            var files=await dialog.StorageProvider.OpenFilePickerAsync(new FilePickerOpenOptions
                            {
                                AllowMultiple=false,Title=T("导入主题包","Import theme"),
                                FileTypeFilter=[new FilePickerFileType("Floe") {Patterns=["*.floeTheme","*.json"]}]
                            });
                            file=files.SingleOrDefault()?.TryGetLocalPath();
                        }
                        if (!Active()) return;
                        if (file==null) { Browse(); return; }
                        source=Path.GetFileName(file);
                        data=await Task.Run(()=>ThemePackage.FromFile(file,operation.Token),operation.Token);
                    }
                    else
                    {
                        source=ThemePackage.PublicSource(address).AbsoluteUri;
                        list.Children.Add(app.Text(T("正在读取…","Loading…"),14));
                        data=await ThemePackage.Download(address,operation.Token);
                    }
                    if (!Active()) return;
                    var package=await Task.Run(()=>ThemePackage.Read(data),operation.Token);
                    if (!Active()) return;
                    loading=null;
                    Show(package,source);
                }
                catch (Exception error) when (error is not OutOfMemoryException)
                {
                    if (!Active()) return;
                    result=T("无法导入，请检查主题包或地址。","Couldn’t import. Check the theme file or URL.");
                    Browse();
                }
                finally { if (loading==operation) loading=null; }
            }
            void Show(ThemePackage package,string source)
            {
                Reset(false);
                var item=package.Theme;
                var card=GridOf("*","76,*,Auto");
                card.Background=app.Surface;
                var wash=Place(card,new SceneWash());
                wash.Show(item,app.Dark);
                var strip=Place(card,new ThemeRibbon { Width=240,Height=48 });
                strip.Set(item);
                card.Height=Math.Clamp(dialog.Bounds.Height-228,180,264);
                var keyColor=app.Dark?item.Dark:item.Light;
                var accent=new SolidColorBrush(keyColor);
                IBrush writing=app.Dark?new SolidColorBrush(Color.Parse("#14161A")):Brushes.White;
                weather=Place(card,new Atmosphere {Tag=item},0,1);
                PreviewMotion();
                var sample=Place(card,app.Box(app.Text(T("新建任务","New task"),13,true),accent,9,item.Compact?7:16),0,1);
                ((TextBlock)sample.Child!).Foreground=writing;
                sample.Margin=new(15,8);
                sample.HorizontalAlignment=HorizontalAlignment.Left;
                sample.VerticalAlignment=VerticalAlignment.Top;
                var inputBar=GridOf("*,Auto");
                Place(inputBar,app.Text(T("发消息给 Floe","Message Floe"),13)).Foreground=app.Muted;
                Place(inputBar,app.Box(app.Glyph("up",writing,15),accent,8,19),1);
                inputBar.Margin=new(14,10);
                var frame=Place(card,new Border { Child=inputBar,BorderBrush=accent,BorderThickness=new(1),
                    CornerRadius=new(item.Compact?8:18), Margin=new(14,6,14,15) },0,2);
                if (item.Glow) frame.BoxShadow=new BoxShadows(new BoxShadow {
                    Color=Color.FromArgb(68,keyColor.R,keyColor.G,keyColor.B), Blur=10 });
                var icon=Place(card,new Image {Source=item.Badge,Width=46,Height=46});
                var watch=new Stopwatch();
                var replay=Action("replay",T("重播","Replay"),()=>{watch.Restart(); timer.Start();});
                replay.HorizontalAlignment=replay.HorizontalContentAlignment=HorizontalAlignment.Stretch;
                void Tick(object? sender,EventArgs e)
                {
                    var t=watch.Elapsed.TotalMilliseconds/item.Duration;
                    if (t>=1 || (!dialog.IsActive && !Program.Smoke) || app.welcomeMark?.MotionAllowed()!=true)
                    { timer.Stop(); strip.Animate(1); icon.RenderTransform=null; return; }
                    strip.Animate(t);
                    double wave=Math.Sin(t*Math.PI*3)*(1-t);
                    icon.RenderTransform=item.Motion switch {
                        "pulse"=>new ScaleTransform(1+wave*.13,1+wave*.13),
                        "drift"=>new TranslateTransform(0,3*wave),
                        _=>new RotateTransform(14*wave) };
                }
                bool animated=item.Motion!="none" && app.welcomeMark?.MotionAllowed()==true;
                if (animated)
                {
                    replay.Content=card;
                    timer.Tick+=Tick;
                    replay.DetachedFromVisualTree+=(_,_)=>{ timer.Stop(); timer.Tick-=Tick; };
                    Hint(replay,T("重播","Replay"));
                    list.Children.Add(replay);
                    watch.Restart(); timer.Start();
                }
                else list.Children.Add(card);
                list.Children.Add(app.Text(Label(item),17,true));
                list.Children.Add(app.Swatches(item));
                if (package.Author!=null) list.Children.Add(app.Text(package.Author,14));
                list.Children.Add(app.Text(source,13));
                bool replaces=packages.ContainsKey(item.Key);
                var accept=Action("apply",replaces ? T("替换并应用","Replace and apply"):T("应用","Apply"),()=>
                {
                    if (inList || !card.IsEffectivelyVisible || !list.Children.Any()) return;
                    Changes[item.Key]=packages[item.Key]=package;
                    Revision++;
                    Choose(item);
                    Close();
                },true);
                accept.Background=accent;
                accept.Foreground=writing;
                footer.Children.Add(accept);
                footer.Children.Add(Action("cancel",T("取消","Cancel"),Back));
            }
            Browse();
            dialog.Activated+=Resume;
            dialog.Deactivated+=Pause;
            app.motionChanged+=PreviewMotion;
            navigation.Push(body,Back,()=>
            {
                open=false;
                dialog.Activated-=Resume;
                dialog.Deactivated-=Pause;
                app.motionChanged-=PreviewMotion;
                weather?.Pause();
                Cancel();
            });
        }
    }
#if DEBUG
    private string? testThemeFile;
#endif
}
