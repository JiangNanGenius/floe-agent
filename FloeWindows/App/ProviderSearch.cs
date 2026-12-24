// SPDX-License-Identifier: MPL-2.0
using Avalonia.Automation;
using Avalonia.Input;
using Avalonia.Interactivity;

namespace Floe.Windows;

internal sealed partial class Workbench
{
    // Match the raw path, including case. System.Uri would canonicalize a pasted
    // path before comparing it and could point a search at another API.
    private static bool MatchesService(string text, ProviderChoice provider)
    {
        if (!text.StartsWith("https://",StringComparison.OrdinalIgnoreCase) ||
            System.Text.Encoding.UTF8.GetByteCount(text)>520 || text.IndexOfAny(['?', '#', '\\'])>=0) return false;
        int slash=text.IndexOf('/',8);
        var host=slash<0 ? text[8..] : text[8..slash];
        if (host.EndsWith(":443",StringComparison.Ordinal)) host=host[..^4];
        if (!host.Equals(provider.Host,StringComparison.OrdinalIgnoreCase)) return false;
        var path=slash<0 ? "" : text[slash..];
        if (path.EndsWith('/')) path=path[..^1];
        int start=provider.Address.IndexOf('/',8);
        return path==(start<0 ? "" : provider.Address[start..]);
    }

    // Search only the bundled labels. Keep the original combo and its index intact:
    // a filter change must never run the endpoint/credential change handlers.
    private (Control Body, Func<bool> Close) ProviderPicker(ComboBox preset, ProviderChoice[] catalog)
    {
        string title = T("搜索供应商","Search providers");
        var header = GridOf("*,Auto");
        Place(header,preset).HorizontalAlignment = HorizontalAlignment.Stretch;
        AutomationProperties.SetName(preset,T("供应商","Provider"));
        var search = new TextBox { Watermark = T("名称、ID 或别名","Name, ID or alias"), MaxLength=521 };
        AutomationProperties.SetName(search,title);
        AutomationProperties.SetAutomationId(search,"settings.providerQuery");
        var results = new StackPanel { Spacing=2 };
        var scroll = new ScrollViewer { Content=results, MaxHeight=148 };
        var panel = new StackPanel { Spacing=4, IsVisible=false, Children={ search,scroll } };
        int revision = 0;
        bool Close()
        {
            if (!panel.IsVisible) return false;
            panel.IsVisible=false;
            revision++;
            results.Children.Clear();
            search.Text="";
            return true;
        }
        void Update()
        {
            if (!panel.IsVisible) return;
            int generation = ++revision;
            results.Children.Clear();
            var query = search.Text?.Trim() ?? "";
            bool url=query.Contains("://",StringComparison.Ordinal);
            var words = query.Split((char[]?)null,StringSplitOptions.RemoveEmptyEntries);
            // A new regional endpoint may also be a legacy search domain on the
            // international preset. Prefer the exact destination without rebinding the combo.
            bool Exact(int i) => i>0 && words.Any(term =>
                term.Equals(catalog[i-1].Host,StringComparison.OrdinalIgnoreCase) ||
                term.Equals(catalog[i-1].Id,StringComparison.OrdinalIgnoreCase));
            foreach (var index in Enumerable.Range(0,catalog.Length+1).OrderByDescending(Exact))
            {
                var provider = index==0 ? null : catalog[index-1];
                var terms = provider?.Terms ?? "自定义 Custom";
                if (url ? provider==null || !MatchesService(query,provider) :
                    !words.All(w => terms.Contains(w,StringComparison.OrdinalIgnoreCase))) continue;
                string label = (string)preset.Items[index]!;
                var row=ButtonOf("",() =>
                {
                    if (revision != generation || !panel.IsEffectivelyVisible ||
                        TopLevel.GetTopLevel(panel) is not Window { IsVisible: true }) return Task.CompletedTask;
                    Close();
                    preset.SelectedIndex=index;
                    preset.Focus();
                    return Task.CompletedTask;
                });
                row.HorizontalAlignment=HorizontalAlignment.Stretch;
                row.HorizontalContentAlignment=HorizontalAlignment.Stretch;
                row.Background=index==preset.SelectedIndex ? GroupColor : Brushes.Transparent;
                row.Padding=new(7,5);
                var name=Single(label,13,index==preset.SelectedIndex);
                var line=GridOf("*,Auto");
                if (provider==null) Place(line,name);
                else
                {
                    // Domain aliases are search terms, never destinations for saved credentials.
                    var address=Single(provider.Host,12);
                    address.Foreground=Muted;
                    Place(line,new StackPanel { Children={name,address} });
                }
                if (index==preset.SelectedIndex) Place(line,Text("✓",13),1);
                row.Content=line;
                Hint(row,label);
                AutomationProperties.SetAutomationId(row,"settings.providerResult."+(provider?.Id ?? "custom"));
                results.Children.Add(row);
            }
            if (results.Children.Count==0) results.Children.Add(Text(T("未找到供应商","No providers found"),13));
            scroll.ScrollToHome();
        }
        var toggle=Place(header,IconAction("search",title,() =>
        {
            if (Close()) { preset.Focus(); return Task.CompletedTask; }
            panel.IsVisible=true;
            Update();
            search.Focus();
            Dispatcher.UIThread.Post(() =>
            {
                if (search.IsKeyboardFocusWithin) search.BringIntoView();
            },DispatcherPriority.Loaded);
            return Task.CompletedTask;
        }),1);
        toggle.IsVisible=catalog.Length>0;
        AutomationProperties.SetAutomationId(toggle,"settings.providerSearch");
        AutomationProperties.SetAutomationId(results,"settings.providerResults");
        search.PropertyChanged += (_,e) => { if(e.Property==TextBox.TextProperty) Update(); };
        preset.SelectionChanged += (_,_) => Close();
        panel.AddHandler(KeyDownEvent, (_,e) =>
        {
            if (e.Handled || e.KeyModifiers!=KeyModifiers.None || TextFlowView.Composing(search)) return;
            if (e.Key==Key.Escape) { Close(); preset.Focus(); e.Handled=true; return; }
            if (e.Key is not (Key.Down or Key.Up)) return;
            var rows=results.Children.OfType<Button>().ToArray();
            int at=Array.FindIndex(rows,b=>b.IsKeyboardFocusWithin);
            if (rows.Length==0 || e.Key==Key.Up && at<0) return;
            Control next=e.Key==Key.Up && at==0 ? search : rows[Math.Clamp(at+(e.Key==Key.Down?1:-1),0,rows.Length-1)];
            e.Handled=true;
            next.Focus();
            next.BringIntoView();
        },RoutingStrategies.Tunnel);
        return (new StackPanel { Spacing=4, Children={header,panel} },Close);
    }
}
