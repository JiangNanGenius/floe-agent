// SPDX-License-Identifier: MPL-2.0
using Avalonia.Automation;
using Avalonia.Input;
using static Floe.Windows.WorkspaceTransfer;

namespace Floe.Windows;

internal sealed partial class Workbench
{
    private async Task<string?> FileNameDialog(WorkspaceFolder folder, Target parent,
        CancellationToken token, Func<bool> fresh, WorkspaceFolder.Document? original=null)
    {
        string? source = original==null ? null : Path.GetRelativePath(folder.Root,original.Path);
        string? initial = Path.GetFileName(source);
        string prefix = source==null ? "workspace.newFolder." : "workspace.rename.";
        string title = source==null ? T("新建文件夹","New Folder") : T("重命名","Rename");
        string label = source==null ? T("文件夹名称","Folder name") : T("文件名","File name");
        string location = HistoryProject(folder.Root) + " · /" +
            (parent.Relative=="." ? "" : parent.Relative.Replace('\\','/'));
        var path = Single(location,13);
        AutomationProperties.SetAutomationId(path,prefix+"location");
        ToolTip.SetTip(path,location);
        var name = new TextBox { Text=initial ?? "", Watermark=label, MaxLength=256 };
        AutomationProperties.SetName(name,label);
        AutomationProperties.SetAutomationId(name,prefix+"name");
        var message = Text("",13);
        AutomationProperties.SetAutomationId(message,prefix+"message");
        var panel = new StackPanel { Spacing=12, Children={ path, name, message } };
        var dialog = Dialog(title,panel,450,260);
        if (Program.Smoke && !ShowActivated) dialog.ShowActivated=false;
        bool busy=false, finished=false;
        var cancel=Do(T("取消","Cancel"),()=>dialog.Close());
        AutomationProperties.SetAutomationId(cancel,prefix+"cancel");
        Button create=null!;
        create=ButtonOf(initial==null ? T("创建","Create") : title,Submit,true);
        AutomationProperties.SetAutomationId(create,prefix+"create");
        var bar=Row(cancel,create);
        bar.HorizontalAlignment=HorizontalAlignment.Right;
        panel.Children.Add(bar);
        bool Valid(string value) => source==null ? FolderName(value) : ValidRename(source,value);
        void Validate()
        {
            if (busy || finished || !name.IsEnabled) return;
            string value = name.Text ?? "";
            create.IsEnabled = Valid(value);
            message.Text = create.IsEnabled || value.Length == 0 || value==initial ? "" :
                initial!=null && !Path.GetExtension(value).Equals(Path.GetExtension(initial),StringComparison.OrdinalIgnoreCase)
                ? T("请保留原扩展名。","Keep the original file extension.") : T("请换一个名称。","Choose another name.");
        }
        bool Live() => !finished && dialog.IsVisible && !token.IsCancellationRequested && fresh();
        async Task Submit()
        {
            if (busy || finished || !create.IsEnabled || TextFlowView.Composing(name)) return;
            var value=name.Text ?? "";
            if (!Valid(value)) { Validate(); return; }
            if (!Live()) { dialog.Close(); return; }
            busy = true;
            name.IsEnabled=create.IsEnabled=cancel.IsEnabled=false;
            message.Text=source==null ? T("正在创建…","Creating…") : T("正在重命名…","Renaming…");
            bool Current() => !token.IsCancellationRequested && Dispatcher.UIThread.Invoke(Live);
            var outcome = source==null
                ? await CreateFolderAsync(folder,parent,value,token,Current)
                : await RenameAsync(folder,source,parent,original!.Hash,value,token,Current);
            busy = false;
            if (finished) return;
            if (!Live()) { dialog.Close(); return; }
            if (outcome.State is Status.Created or Status.Moved) { dialog.Close(outcome.Relative); return; }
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
                message.Text=source!=null
                    ? outcome.State==Status.Uncertain
                        ? T("未确认重命名结果，请刷新目录。","Rename not confirmed. Reload the folder.")
                        : T("无法重命名，请刷新并检查文件。","Cannot rename. Reload and check the file.")
                    : outcome.State == Status.Uncertain
                    ? T("未确认创建结果，请刷新目录。","Creation not confirmed. Reload the folder.")
                    : T("无法创建，请刷新目录并检查权限。","Cannot create folder. Reload and check permissions.");
                cancel.Focus();
            }
        }
        name.TextChanged+=(_,_)=>Validate();
        dialog.Opened+=(_,_) =>
        {
            name.Focus();
            if (initial==null) return;
            name.SelectionStart=0;
            name.SelectionEnd=Path.GetFileNameWithoutExtension(initial).Length;
        };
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
