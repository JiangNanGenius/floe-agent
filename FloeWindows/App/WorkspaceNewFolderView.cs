// SPDX-License-Identifier: MPL-2.0
using Avalonia.Automation;
using Avalonia.Input;
using static Floe.Windows.WorkspaceTransfer;

namespace Floe.Windows;

internal sealed partial class Workbench
{
    private async Task<string?> NewFolderDialog(WorkspaceFolder folder, Target parent,
        CancellationToken token, Func<bool> fresh)
    {
        string title = T("新建文件夹","New Folder");
        string label = T("文件夹名称","Folder name");
        string location = HistoryProject(folder.Root) + " · /" +
            (parent.Relative=="." ? "" : parent.Relative.Replace('\\','/'));
        var path = Single(location,13);
        AutomationProperties.SetAutomationId(path,"workspace.newFolder.location");
        ToolTip.SetTip(path,location);
        var name = new TextBox { Watermark=label, MaxLength=256 };
        AutomationProperties.SetName(name,label);
        AutomationProperties.SetAutomationId(name,"workspace.newFolder.name");
        var message = Text("",13);
        AutomationProperties.SetAutomationId(message,"workspace.newFolder.message");
        var panel = new StackPanel { Spacing=12, Children={ path, name, message } };
        var dialog = Dialog(title,panel,450,260);
        if (Program.Smoke && !ShowActivated) dialog.ShowActivated=false;
        bool busy=false, finished=false;
        var cancel=Do(T("取消","Cancel"),()=>dialog.Close());
        AutomationProperties.SetAutomationId(cancel,"workspace.newFolder.cancel");
        Button create=null!;
        create=ButtonOf(T("创建","Create"),Submit,true);
        AutomationProperties.SetAutomationId(create,"workspace.newFolder.create");
        var bar=Row(cancel,create);
        bar.HorizontalAlignment=HorizontalAlignment.Right;
        panel.Children.Add(bar);
        void Validate()
        {
            if (busy || finished || !name.IsEnabled) return;
            string value = name.Text ?? "";
            create.IsEnabled = FolderName(value);
            message.Text = create.IsEnabled || value.Length == 0 ? "" : T("请换一个名称。","Choose another name.");
        }
        bool Live() => !finished && dialog.IsVisible && !token.IsCancellationRequested && fresh();
        async Task Submit()
        {
            if (busy || finished || !create.IsEnabled || TextFlowView.Composing(name)) return;
            var value=name.Text ?? "";
            if (!FolderName(value)) { Validate(); return; }
            if (!Live()) { dialog.Close(); return; }
            busy = true;
            name.IsEnabled=create.IsEnabled=cancel.IsEnabled=false;
            message.Text=T("正在创建…","Creating…");
            var outcome = await CreateFolderAsync(folder,parent,value,token,() =>
                !token.IsCancellationRequested && Dispatcher.UIThread.Invoke(Live));
            busy = false;
            if (finished) return;
            if (!Live()) { dialog.Close(); return; }
            if (outcome.State == Status.Created) { dialog.Close(outcome.Relative); return; }
            cancel.IsEnabled=true;
            if (outcome.State==Status.Conflict)
            {
                message.Text=T("该名称已被使用。","Name already in use.");
                name.IsEnabled=true;
                name.Focus();
                name.SelectAll();
            }
            else
            {
                message.Text=outcome.State == Status.Uncertain
                    ? T("未确认创建结果，请刷新目录。","Creation not confirmed. Reload the folder.")
                    : T("无法创建，请刷新目录并检查权限。","Cannot create folder. Reload and check permissions.");
                cancel.Focus();
            }
        }
        name.TextChanged+=(_,_)=>Validate();
        dialog.Opened+=(_,_)=>name.Focus();
        dialog.Closing+=(_,e)=>{ if (busy && !token.IsCancellationRequested && !Exiting) e.Cancel=true; };
        dialog.Closed+=(_,_)=>finished=true;
        dialog.KeyDown+=async (_,e)=>
        {
            if (busy || e.Handled || e.KeyModifiers!=KeyModifiers.None || TextFlowView.Composing(name)) return;
            if (e.Key==Key.Escape) { e.Handled=true; dialog.Close(); }
            else if (e.Key==Key.Enter && name.IsFocused) { e.Handled=true; await Submit(); }
        };
        Validate();
        using var registration=token.Register(()=>Dispatcher.UIThread.Post(()=>
        {
            if (!finished && dialog.IsVisible) dialog.Close();
        }));
        return await dialog.ShowDialog<string?>(this);
    }
}
