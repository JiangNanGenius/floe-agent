// SPDX-License-Identifier: MPL-2.0
using Avalonia.Automation;
using Avalonia.Input;
using Avalonia.Interactivity;
using Avalonia.LogicalTree;
using Avalonia.VisualTree;

namespace Floe.Windows;

internal sealed partial class Workbench
{
    private bool settingsOpen;

    // One modal owner. The same controls remain mounted when switching between
    // a split view and a compact list/detail stack, including unsaved fields.
    private sealed class SettingsNavigation(Workbench app, Window window, string? destination = null)
    {
        private readonly Grid frame = GridOf("184,*");
        private readonly Grid categories = GridOf("*","*,Auto");
        private readonly Grid pane = GridOf("*","Auto,*");
        private readonly Grid section = GridOf("*","*,Auto");
        private readonly Border child = new();
        private Button back = null!, done = null!;
        private bool compact, atList, selected, editing;
        private Action? childBack, leaveChild;
        private Func<bool> dismissPicker = null!;
        private Action cancelEditor = null!;
        private Button? active;
        internal event Action? SectionHidden;
        internal bool AtList => compact && atList;
        internal bool InChild => leaveChild != null;

        internal void Mount(Control sidebar, Control page, Control footer, Control picker, Func<bool> dismiss,
            Action cancel, bool direct)
        {
            dismissPicker = dismiss;
            cancelEditor = cancel;
            Place(frame,categories);
            Place(frame,pane,1);
            Place(categories,sidebar);
            done = Place(categories,app.Do(app.T("完成","Done"),window.Close),0,1);
            done.HorizontalAlignment=HorizontalAlignment.Right;
            done.Margin=new(10);
            AutomationProperties.SetAutomationId(done,"settings.done");
            back = Place(pane,app.Do("",Back));
            back.Margin=new(10,5,0,0);
            AutomationProperties.SetAutomationId(back,"settings.back");
            Place(pane,section,0,1);
            Place(pane,child,0,1);
            Place(section,page);
            Place(section,footer,0,1);
            window.Content=frame;
            selected=direct;
            window.SizeChanged+=(_,e)=>Resize(e.NewSize.Width);
            window.Opened+=(_,_)=>Resize(window.ClientSize.Width);
            window.Closed+=(_,_)=>CloseChild();
            window.AddHandler(KeyDownEvent, Escape, RoutingStrategies.Tunnel);
            window.AddHandler(PointerPressedEvent, (_,e) =>
            {
                if (e.Handled || e.Source is not Visual hit || picker==hit || picker.IsVisualAncestorOf(hit) ||
                    !picker.IsEffectivelyVisible || TopLevel.GetTopLevel(hit)!=window) return;
                // Collapsing provider results can move the target under the pointer.
                // Only fixed navigation outside the scrolling form may use this press.
                if (dismissPicker() && section.IsVisualAncestorOf(hit)) e.Handled=true;
            },RoutingStrategies.Tunnel);
            Resize(window.Width);
        }

        private void Resize(double width)
        {
            if (width<=0 || compact == (width<740) && window.IsVisible) return;
            compact=width<740;
            atList=compact && !selected && !InChild;
            frame.ColumnDefinitions[0].Width=new GridLength(compact ? 0 : 184);
            Grid.SetColumn(categories,compact ? 1 : 0);
            Refresh();
        }
        private void Refresh()
        {
            if (section.IsEffectivelyVisible && (AtList || InChild)) SectionHidden?.Invoke();
            categories.IsVisible=!compact || atList;
            done.IsVisible=AtList;
            pane.IsVisible=!AtList;
            section.IsVisible=!InChild;
            child.IsVisible=InChild;
            back.IsVisible=compact || editing || InChild;
            back.Content="‹  "+(InChild ? app.T("返回","Back") : editing
                ? app.T("模型供应商","Model providers") : destination ?? app.T("设置","Settings"));
        }
        internal void Show(Button current, bool edit)
        {
            CloseChild();
            active=current;
            editing=edit;
            if (window.IsVisible) selected=true;
            atList=compact && !selected;
            Refresh();
        }
        internal void Push(Control body, Action goBack, Action cleanup)
        {
            if (InChild || !window.IsVisible || AtList) return;
            Dismiss();
            selected=true;
            leaveChild=cleanup;
            childBack=goBack;
            child.Child=body;
            Refresh();
            back.Focus();
        }
        internal void CloseChild()
        {
            if (leaveChild is not { } cleanup) return;
            leaveChild=childBack=null;
            cleanup();
            child.Child=null;
            Refresh();
        }
        internal void Search()
        {
            Dismiss();
            CloseChild();
            if (!compact) return;
            selected=false;
            atList=true;
            Refresh();
        }
        internal bool Dropdown() => window.GetLogicalDescendants().OfType<ComboBox>().Any(c=>c.IsDropDownOpen);
        internal void Dismiss()
        {
            foreach (var box in window.GetLogicalDescendants().OfType<ComboBox>().Where(c=>c.IsDropDownOpen).ToArray())
                box.IsDropDownOpen=false;
            dismissPicker();
        }
        private void Back()
        {
            if (window.OwnedWindows.Count!=0 || !window.IsVisible) return;
            if (AtList) { window.Close(); return; }
            if (dismissPicker()) return;
            if (childBack!=null) { childBack(); return; }
            if (editing) { cancelEditor(); return; }
            if (!compact) { window.Close(); return; }
            Search();
            if (active is { IsEffectivelyVisible:true }) active.Focus();
            else SettingsTarget(window,"find")?.Focus();
        }
        private void Escape(object? sender, KeyEventArgs e)
        {
            if (e.Handled || e.Key!=Key.Escape || e.KeyModifiers!=KeyModifiers.None ||
                e.Source is TextBox box && TextFlowView.Composing(box) || window.OwnedWindows.Count!=0) return;
            // Popup roots handle their own input. For an event routed through the
            // owning ComboBox, dismiss just that popup before considering Back.
            if (window.GetLogicalDescendants().OfType<ComboBox>().FirstOrDefault(c=>c.IsDropDownOpen) is { } open)
            { e.Handled=true; open.IsDropDownOpen=false; return; }
            if (categories.IsKeyboardFocusWithin && SettingsTarget(window,"find") is TextBox { Text.Length: >0 } query)
            {
                e.Handled=true;
                query.Clear();
                query.Focus();
                return;
            }
            e.Handled=true;
            Back();
        }
    }
}
