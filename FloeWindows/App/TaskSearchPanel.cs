// SPDX-License-Identifier: MPL-2.0
using Avalonia.Automation;
using Avalonia.Input;
using Avalonia.Interactivity;
using Avalonia.VisualTree;

namespace Floe.Windows;

internal sealed partial class Workbench
{
    private StackPanel taskMatches = new();
    private Action<bool>? dismissTaskSearch;

    private void CloseTaskSearch(bool restore = false) => dismissTaskSearch?.Invoke(restore);

    private void FindTask()
    {
        if (closing || Exiting || updating || OwnedWindows.Count != 0 || textFlow?.BlocksFind == true ||
            selection != null || FocusManager?.GetFocusedElement() is TextBox active && TextFlowView.Composing(active)) return;
        if (dismissTaskSearch != null) { search.Focus(); search.SelectAll(); return; }
        var before = FocusManager?.GetFocusedElement() as Control;
        var prior = before as TextBox;
        int start = prior?.SelectionStart ?? 0, end = prior?.SelectionEnd ?? 0;
        var originalText = prior?.Text;
        var host = shell;
        var suspended = host.Children.Where(c => c.IsEnabled).ToArray();
        var shield = new Border { Background = new SolidColorBrush(Color.FromArgb((byte)(Dark ? 139 : 78), 0, 0, 0)), ZIndex = 500 };
        Grid.SetColumnSpan(shield, host.ColumnDefinitions.Count);
        var content = GridOf("*", "Auto,Auto,*");
        var panel = new Border { Width = 560, Height = 420, Padding = new(16), CornerRadius = new(16),
            BoxShadow = new BoxShadows(new BoxShadow { Color = Color.FromArgb(54, 0, 0, 0), Blur = 22, OffsetY = 5 }),
            Background = Surface, Child = content, VerticalAlignment = VerticalAlignment.Center, HorizontalAlignment = HorizontalAlignment.Center };
        shield.Child = panel;
        var head = Place(content, GridOf("*,Auto"));
        var title = T("搜索任务", "Search tasks");
        Place(head, Single(title, 16, true));
        var field = search = Place(content, new TextBox { Watermark = T("搜索标题和正文", "Search titles and messages"),
            Margin = new(0, 10, 0, 8), CornerRadius = new(10) }, 0, 1);
        AutomationProperties.SetName(field, title);
        AutomationProperties.SetAutomationId(field, "taskSearch.input");
        var done = Place(head, Do(T("完成","Done"), () => Dismiss(true)), 1);
        AutomationProperties.SetAutomationId(done, "taskSearch.done");
        var matches = taskMatches = new StackPanel { Spacing = 3, Focusable = true, IsTabStop = false };
        matches.LostFocus += (_, e) => { if (e.Source == matches) matches.Tag = null; };
        var results = Place(content, new ScrollViewer { Content = matches }, 0, 2);
        AutomationProperties.SetAutomationId(results,"taskSearch.results");
        void Dismiss(bool restore)
        {
            if (search != field || dismissTaskSearch == null) return;
            dismissTaskSearch = null;
            CancelSearch(ref sidebarSearch);
            host.Children.Remove(shield);
            foreach (var c in suspended) c.IsEnabled = true;
            search = new TextBox { IsVisible = false };
            taskMatches = new();
            renderedSidebarFilter = "";
            if (!restore || Exiting || closing) return;
            if (before is { IsEffectivelyVisible: true, IsEffectivelyEnabled: true } &&
                before.IsAttachedToVisualTree() && before.Focus())
            {
                if (prior != null && prior.Text == originalText)
                { prior.SelectionStart = start; prior.SelectionEnd = end; }
            }
            else FocusComposer();
        }
        field.TextChanged += (_,_) =>
        {
            if (search != field || Exiting || closing || field.Text?.Trim() == renderedSidebarFilter) return;
            results.ScrollToHome();
            LoadThreads(lookupOnly:true);
        };
        shield.PointerPressed += (_,e) =>
        {
            if (e.Source != shield) return;
            e.Handled = true;
            Dismiss(true);
        };
        shield.AddHandler(KeyDownEvent, (_,e) =>
        {
            if (e.Handled || search != field || OwnedWindows.Count != 0 || TextFlowView.Composing(field)) return;
            if (e.Key == Key.Escape) { e.Handled=true; Dismiss(true); }
            else if (e.Source == field && e.KeyModifiers == KeyModifiers.None &&
                e.Key is Key.Enter or Key.Down && matches.Children.FirstOrDefault() is Button first)
            {
                e.Handled=true;
                if (e.Key == Key.Down) first.Focus();
                else first.RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
            }
        }, RoutingStrategies.Tunnel);
        dismissTaskSearch = Dismiss;
        host.Children.Add(shield);
        foreach (var c in suspended) c.IsEnabled = false;
        field.Focus();
    }
}
