// SPDX-License-Identifier: MPL-2.0
using Avalonia.Automation;
using Avalonia.Input;
using Avalonia.VisualTree;

namespace Floe.Windows;

internal sealed partial class Store
{
    // A selection refers to a particular snapshot, including the run and archive state.
    // Fail the entire transaction if a task changed after the selection was presented.
    internal bool ChangeArchive(Conversation[] selection, bool restore)
    {
        if (selection.Length == 0) return false;
        Exec("BEGIN IMMEDIATE");
        try
        {
            var rows = Threads().ToDictionary(t => t.Id);
            var flags = HistoryFlags();
            foreach (var t in selection)
            {
                if (rows.GetValueOrDefault(t.Id) != t || t.Outcome == "running" ||
                    (flags.GetValueOrDefault(t.Id) == "archived") != restore)
                {
                    Exec("ROLLBACK"); return false;
                }
            }
            foreach (var t in selection) FlagHistory(t.Id,restore ? null : "archived");
            Exec("COMMIT");
            return true;
        }
        catch { Exec("ROLLBACK"); throw; }
    }
}

internal sealed partial class Workbench
{
    private void BatchButton(List<Conversation> visible)
    {
        var tasks = visible.Where(t => t.Outcome!="running" && app.Active?.Id!=t.Id).ToArray();
        if (tasks.Length==0) return;
        bool restore = centerPage==CenterPage.Archived;
        var label = restore ? T("批量恢复","Restore tasks") : T("批量归档","Archive tasks");
        Button button=null!;
        button=Nav("list",label,async () =>
        {
            if (!button.IsAttachedToVisualTree() || closing || Exiting) return;
            var sheet = GridOf("*","Auto,*,Auto,Auto");
            sheet.Margin = new(20);
            var toolbar = Place(sheet,GridOf("*,Auto"));
            Place(toolbar,Text(label,18,true)).VerticalAlignment=VerticalAlignment.Center;
            var options = new List<(CheckBox Box,Conversation Row)>();
            var list = new StackPanel { Spacing=3 };
            Place(sheet,new ScrollViewer { Content=list,Margin=new(0,10) },0,1);
            var status = Place(sheet,Text("",13),0,2);
            var dialog = Dialog(label,new Border(),560,490);
            dialog.Content=sheet;
            var action = restore ? T("恢复","Restore") : T("归档","Archive");
            var apply = Do(action,() =>
            {
                var targets=options.Where(o=>o.Box.IsChecked==true).Select(o=>o.Row).ToArray();
                if (closing || Exiting || targets.Length==0) return;
                bool leave=!restore && targets.Any(t=>t.Id==selected?.Id);
                if (leave && !FlushDraft()) { status.Text=DraftFailure; return; }
                try
                {
                    if (targets.Any(t=>app.Active?.Id==t.Id) || !db.ChangeArchive(targets,restore))
                    {
                        status.Text=T("任务已变化，请返回并重新选择。","Tasks changed. Go back and select again.");
                        return;
                    }
                }
                catch { status.Text=T("未保存，请检查本地存储。","Not saved. Check local storage."); return; }
                dialog.Close();
                if (leave) Select(null,project); else LoadThreads();
                Notice(restore ? T($"已恢复 {targets.Length} 项",$"Restored {targets.Length} tasks") :
                    T($"已归档 {targets.Length} 项",$"Archived {targets.Length} tasks"));
            },true);
            apply.IsEnabled=false;
            var cancel=Do(T("取消","Cancel"),()=>dialog.Close());
            var bottom=Place(sheet,Row(cancel,apply),0,3);
            bottom.HorizontalAlignment=HorizontalAlignment.Right;
            dialog.KeyDown+=(_,e)=>{ if (e.Key==Key.Escape) { e.Handled=true; dialog.Close(); } };
            int count=0;
            var all=Place(toolbar,Do(T("全选","Select all"),()=>
            {
                bool check=count!=options.Count;
                foreach (var option in options) option.Box.IsChecked=check;
            }),1);
            foreach (var task in tasks)
            {
                var text = task.Title+(task.Root.Length==0 ? "" : "  ·  "+WorkspaceLabel(task.Root));
                var check = new CheckBox { Content=Single(text),HorizontalAlignment=HorizontalAlignment.Stretch };
                AutomationProperties.SetName(check,text);
                check.IsCheckedChanged+=(_,_) =>
                {
                    count+=check.IsChecked==true ? 1 : -1;
                    all.Content=count==options.Count ? T("取消全选","Deselect all") : T("全选","Select all");
                    apply.IsEnabled=count>0;
                    apply.Content=action+" ("+count+")";
                };
                options.Add((check,task)); list.Children.Add(check);
            }
            await dialog.ShowDialog(this);
        });
        AutomationProperties.SetAutomationId(button,"center.batch");
        centerActions.Children.Add(button);
    }
}
