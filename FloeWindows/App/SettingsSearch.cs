// SPDX-License-Identifier: MPL-2.0
using Avalonia.Automation;
using Avalonia.Input;
using Avalonia.Interactivity;
using Avalonia.LogicalTree;

namespace Floe.Windows;

internal sealed partial class Workbench
{
    // Terms are product copy only. Never build a search document from model
    // profiles, folder names, text boxes, accessibility values or the visual tree.
    private sealed record Setting(int Page, string Terms, Func<Control?> Target, Func<bool>? Available = null);

    private Control SettingsSidebar(Window owner, List<Button> categories, Setting[] settings,
        Action<int> show, SettingsNavigation navigation, Border marker, out Action<int> navigate, out Action refresh)
    {
        var side = GridOf("*","Auto,*");
        side.Margin = new(10,12);
        string prompt = T("搜索设置","Search settings");
        var icon = Glyph("search",Muted,15);
        icon.Margin = new(7,0,0,0);
        var query = Place(side, new TextBox {
            MaxLength=96, Watermark=prompt, InnerLeftContent=icon,
            Padding=new(6,7), CornerRadius=new(8), Margin=new(0,0,0,8), MinHeight=38,
            VerticalContentAlignment=VerticalAlignment.Center
        });
        AutomationProperties.SetName(query,prompt);
        AutomationProperties.SetAutomationId(query,"settings.find");
        var clear = IconAction("remove",T("清除搜索","Clear search"),() =>
        {
            query.Clear();
            query.Focus();
            return Task.CompletedTask;
        });
        clear.Padding=new(6);
        clear.IsVisible=false;
        AutomationProperties.SetAutomationId(clear,"settings.clear");
        query.InnerRightContent=clear;
        var nav = new StackPanel { Spacing=4 };
        var empty = Text(T("没有匹配的设置","No matching settings"),13);
        empty.Margin = new(8);
        empty.Foreground=Muted;
        empty.IsVisible=false;
        AutomationProperties.SetAutomationId(empty,"settings.empty");
        nav.Children.Add(empty);
        var scroll = Place(side,new ScrollViewer { Content=nav },0,1);
        var matches = new Setting?[categories.Count];
        int revision = 0;
        Control? located=null;
        void Position(object? sender, EventArgs e)
        {
            if (located is not { IsEffectivelyVisible:true } target || marker.Parent is not Grid pane ||
                target.TranslatePoint(new Point(),pane) is not { } point) { HideMarker(); return; }
            double y = Math.Round(point.Y + (target.Bounds.Height-marker.Height)/2);
            if (marker.RenderTransform is not TranslateTransform offset || offset.Y!=y)
                marker.RenderTransform = new TranslateTransform(10,y);
            marker.IsVisible=true;
        }
        void HideMarker()
        {
            if (located != null) located.LayoutUpdated -= Position;
            marker.IsVisible=false;
            located=null;
        }
        owner.Closed+=(_,_)=>HideMarker();
        void Filter()
        {
            revision++;
            HideMarker();
            string raw = query.Text ?? "";
            clear.IsVisible=raw.Length>0;
            var words = raw.Split((char[]?)null,StringSplitOptions.RemoveEmptyEntries);
            Array.Clear(matches);
            if (words.Length != 0)
                foreach (var setting in settings.OrderByDescending(s =>
                    s.Terms.Contains(raw.Trim(),StringComparison.OrdinalIgnoreCase)))
                    if (matches[setting.Page] == null && setting.Available?.Invoke() != false &&
                        words.All(word => setting.Terms.Contains(word,StringComparison.OrdinalIgnoreCase)))
                        matches[setting.Page]=setting;
            for (int i=0;i<categories.Count;i++)
                categories[i].IsVisible=words.Length==0 || matches[i]!=null;
            empty.IsVisible=!categories.Any(b=>b.IsVisible);
            scroll.ScrollToHome();
        }
        void Navigate(int page)
        {
            if (!owner.IsVisible || !categories[page].IsEffectivelyVisible) return;
            var match = matches[page];
            if (match?.Available?.Invoke()==false) { Filter(); return; }
            HideMarker();
            int ticket=++revision;
            show(page);
            if (match==null)
            {
                if (!categories[page].IsEffectivelyVisible) SettingsTarget(owner,"title")?.Focus();
                return;
            }
            // Resolve only after the existing lazily-built page has been attached.
            Dispatcher.UIThread.Post(() =>
            {
                if (ticket!=revision || !owner.IsVisible || match.Available?.Invoke()==false ||
                    match.Target() is not { IsEffectivelyVisible:true } control ||
                    TopLevel.GetTopLevel(control)!=owner) return;
                if (control.IsEffectivelyEnabled) control.Focus();
                control.BringIntoView();
                located=control;
                control.LayoutUpdated+=Position;
                Position(null,EventArgs.Empty);
            },DispatcherPriority.Loaded);
        }
        for (int i=0;i<categories.Count;i++)
        {
            var button=categories[i];
            AutomationProperties.SetAutomationId(button,"settings.page."+i);
            nav.Children.Add(button);
        }
        query.TextChanging+=(_,_)=>Filter();
        owner.AddHandler(KeyDownEvent, (_,e)=>
        {
            if (e.Handled || navigation.Dropdown() || e.Source is TextBox box && TextFlowView.Composing(box)) return;
            if (e.KeyModifiers==KeyModifiers.Control && e.Key==Key.F)
            {
                e.Handled=true;
                revision++;
                HideMarker();
                navigation.Search();
                query.Focus();
                query.SelectAll();
                return;
            }
            if (e.KeyModifiers!=KeyModifiers.None || !side.IsKeyboardFocusWithin) return;
            if (e.Key==Key.Escape && clear.IsVisible)
            {
                e.Handled=true;
                query.Clear();
                query.Focus();
                return;
            }
            if (e.Key==Key.Enter && query.IsFocused)
            {
                e.Handled=true;
                int first=categories.FindIndex(b=>b.IsVisible);
                if (first>=0 && matches[first]!=null) categories[first].RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
                return;
            }
            if (e.Key is not (Key.Up or Key.Down)) return;
            e.Handled=true;
            var rows=categories.Where(b=>b.IsVisible).ToArray();
            int current=Array.FindIndex(rows,b=>b.IsFocused);
            int next=current+(e.Key==Key.Down?1:-1);
            if (next<0) query.Focus();
            else if (next<rows.Length) rows[next].Focus(NavigationMethod.Tab);
        },RoutingStrategies.Tunnel);
        refresh=Filter;
        navigate=Navigate;
        return Box(side,settingsSurface,0,0);
    }

    private static Control? SettingsTarget(Control section, string id) =>
        section.GetLogicalDescendants().OfType<Control>().FirstOrDefault(c =>
            AutomationProperties.GetAutomationId(c)=="settings."+id);
}
