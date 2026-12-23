// SPDX-License-Identifier: MPL-2.0
using Avalonia.Automation;
using Avalonia.Input;

namespace Floe.Windows;

internal sealed partial class Workbench
{
    private Window? delegationWindow;
    private Conversation? DelegationOwner(Conversation? task) =>
        task != null && app.Active is { } live && live.Id == task.Id && live.Root == task.Root ? live : task;

    private bool HasDelegations(Conversation? task) =>
        DelegationOwner(task) is { Run: not null } owner && db.HasDelegation(owner);

    private string ChildStatus(string state) => state switch
    {
        "running" => T("运行中", "Running"),
        "ok" => T("已完成", "Completed"),
        "cancelled" => T("已取消", "Cancelled"),
        "interrupted" => T("执行中断", "Interrupted"),
        "budgetExhausted" => T("达到执行上限", "Limit reached"),
        "toolError" => T("工具未获准或执行失败", "Tool denied or failed"),
        _ => T("模型未返回有效结果", "No valid model result")
    };

    private async Task ShowDelegations()
    {
        if (delegationWindow != null) { delegationWindow.Activate(); return; }
        if (Exiting || closing || updating || DelegationOwner(selected) is not { Run: not null } owner) return;
        bool Bound() => !Exiting && !closing && !updating && DelegationOwner(selected) is { } current &&
            current.Id == owner.Id && current.Run == owner.Run && current.Root == owner.Root;
        var window = new Window {
            Title = T("子代理", "Subagents"), Background = Surface, Foreground = Ink, Icon = Icon,
            Width = 680, Height = 525, MinWidth = 370, MinHeight = 330,
            WindowStartupLocation = WindowStartupLocation.CenterOwner
        };
        var body = GridOf("*","Auto,Auto,*,Auto");
        body.Margin = new(18);
        window.Content = body;
        var heading = Place(body,Text(owner.Title,16,true));
        heading.MaxLines = 2;
        heading.TextTrimming = TextTrimming.CharacterEllipsis;
        var list = Place(body,new ListBox { MaxHeight=145, Margin=new(0,12), Background=PanelColor },0,1);
        AutomationProperties.SetAutomationId(list,"delegation.children");
        var details = new StackPanel { Spacing=10 };
        var prompt = Plain("");
        var phase = Text("",13,true);
        var output = Plain("");
        details.Children.Add(prompt);
        details.Children.Add(phase);
        details.Children.Add(output);
        Place(body,new ScrollViewer { Content=details },0,2);
        var actions = Place(body,GridOf("Auto,*,Auto"),0,3);
        actions.Margin = new(0,12,0,0);
        var children = new List<DelegationRecord>();
        DelegationRecord? Current()
        {
            int index = list.SelectedIndex;
            return index >= 0 && index < children.Count ? children[index] : null;
        }
        var stop = Place(actions,Do(T("取消子任务","Cancel Subtask"),() =>
        {
            if (Bound() && Current() is { State:"running" } job) app.CancelDelegation(owner,job.Id);
        }));
        AutomationProperties.SetAutomationId(stop,"delegation.cancel");
        Place(actions, Do(T("完成","Done"),window.Close,true),2);
        bool closed = false;
        void Display()
        {
            var row = Current();
            var live = row == null ? null : app.DelegationProgress(owner,row.Id);
            stop.IsVisible = row?.State == "running" && live != null;
            prompt.Text = row?.TaskText ?? "";
            phase.Text = row == null ? T("暂无子任务","No subtasks") : ChildStatus(row.State);
            if (row != null)
            {
                string start = DateTimeOffset.FromUnixTimeMilliseconds(row.Started).ToLocalTime().ToString("T");
                phase.Text += "  ·  " + start;
                if (live is { Reads: > 0 } p) phase.Text += T($"  ·  已读取 {p.Reads} 个文件",$"  ·  {p.Reads} files read");
            }
            var text = live?.Text ?? row?.Answer ?? "";
            if (text != output.Text) output.Text = text;
        }
        void Update()
        {
            if (closed) return;
            // Do not leave an approval trapped under this detail dialog.
            if (!Bound() || app.Pending != null) { window.Close(); return; }
            var rows = db.Delegations(owner);
            if (!children.SequenceEqual(rows))
            {
                string? selectedID = Current()?.Id;
                children = rows;
                list.IsVisible = rows.Count > 1;
                list.ItemsSource = rows.Select(r => ChildStatus(r.State) + "  ·  " +
                    RuntimeText(r.TaskText.ReplaceLineEndings(" "),90)).ToArray();
                list.SelectedIndex = rows.Count==0 ? -1 : Math.Max(0,rows.FindIndex(x=>x.Id==selectedID));
            }
            Display();
        }
        list.SelectionChanged += (_,_) => Display();
        var timer = new DispatcherTimer { Interval = TimeSpan.FromMilliseconds(300) };
        timer.Tick += (_,_) => Update();
        window.Opened += (_,_) => { timer.Start(); Update(); };
        window.Closed += (_,_) => { closed=true; timer.Stop(); };
        window.KeyDown += (_,e) => { if (e.Key == Key.Escape) { e.Handled = true; window.Close(); } };
        delegationWindow=window;
        try { await window.ShowDialog(this); }
        finally { timer.Stop(); delegationWindow=null; }
    }
}
