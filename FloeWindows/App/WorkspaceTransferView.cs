// SPDX-License-Identifier: MPL-2.0
using Avalonia.Automation;
using static Floe.Windows.WorkspaceTransfer;

namespace Floe.Windows;

internal sealed partial class Workbench
{
    private bool transferringWorkspaceFile;

    private async Task<bool> TransferWorkspaceFile(WorkspaceFolder folder,WorkspaceFolder.Item item,
        string expectedHash,bool trash,CancellationToken token,Func<bool> fresh)
    {
        if (transferringWorkspaceFile || item.Directory || token.IsCancellationRequested || !fresh()) return false;
        transferringWorkspaceFile=true;
        try
        {
            Window owner=this;
            while (owner.OwnedWindows.LastOrDefault(x=>x.IsVisible) is Window child) owner=child;
            bool Active() => !token.IsCancellationRequested && !Exiting && !closing && !updating && owner.IsVisible && fresh();
            bool Current() => !token.IsCancellationRequested && Dispatcher.UIThread.Invoke(Active);
            string path=item.Relative;
            string title=trash ? T("移到回收站","Move to Recycle Bin") : T("移动文件","Move file");
            async Task<bool> Ask(string description,string? action)
            {
                if (!Active()) return false;
                var panel=new StackPanel { Spacing=16, Children={ Text(description) } };
                var dialog=Dialog(title,panel,460,236);
                var cancel=Do(action==null ? T("关闭","Close") : T("取消","Cancel"),()=>dialog.Close(false));
                cancel.IsCancel=true;
                var buttons=Row(cancel);
                if (action!=null) buttons.Children.Add(Do(action,()=>dialog.Close(true),true));
                panel.Children.Add(buttons);
                using var reg=token.Register(()=>Dispatcher.UIThread.Post(()=>{ if (dialog.IsVisible) dialog.Close(false); }));
                return await dialog.ShowDialog<bool>(owner) && Active();
            }
            Result outcome;
            if (trash)
            {
                if (!await Ask(T($"将「{path}」移到系统回收站？",$"Move “{path}” to the system Recycle Bin?"),title)) return false;
                outcome=await WorkspaceTransfer.RecycleAsync(folder,path,expectedHash,token,Current);
            }
            else
            {
                var destination=await ChooseTransferFolder(owner,folder,path,token,Active);
                if (destination==null || !Active()) return false;
                outcome=await WorkspaceTransfer.MoveAsync(folder,path,destination,expectedHash,false,token,Current);
                if (outcome.State==Status.Conflict)
                {
                    string name=Path.GetFileName(path);
                    if (!await Ask(T($"已存在「{name}」。自动为移入的文件改名？",
                                    $"“{name}” already exists. Rename the incoming file automatically?"),
                                    T("保留两份","Keep both"))) return false;
                    outcome=await WorkspaceTransfer.MoveAsync(folder,path,destination,expectedHash,true,token,Current);
                }
            }
            if (!Active()) return false;
            if (outcome.State is Status.Moved or Status.Recycled) return true;
            if (outcome.State==Status.Cancelled) return false;
            await Ask(outcome.State switch
            {
                Status.Unsupported => T("系统回收站不可用。没有永久删除文件。","Recycle Bin unavailable. No permanent deletion was requested."),
                Status.Changed => T("文件或目录已变化，请刷新后重试。","File or folder changed. Refresh and try again."),
                Status.Conflict => T("目标已存在，请选择其他文件夹。","Destination exists. Choose a different folder."),
                Status.Uncertain => T("无法确认结果，请先刷新文件列表并查看回收站。","Result unknown. Check the file list and Recycle Bin before retrying."),
                _ => T("未完成操作，请刷新并检查文件权限。","Operation not completed. Refresh and check file permissions.")
            },null);
            return false;
        }
        catch (OperationCanceledException) { return false; }
        catch (Exception)
        {
            if (!token.IsCancellationRequested && fresh())
                Notice(T("文件操作未完成，请刷新后检查。","File operation incomplete. Refresh to check."),true);
            return false;
        }
        finally { transferringWorkspaceFile=false; }
    }

    private async Task<Target?> ChooseTransferFolder(Window owner,WorkspaceFolder folder,string source,
        CancellationToken token,Func<bool> active)
    {
        var name=Text(Path.GetFileName(source),15,true);
        name.TextTrimming=TextTrimming.CharacterEllipsis;
        name.MaxLines=1;
        var location=Text("");
        var list=new ListBox { Height=232 };
        AutomationProperties.SetName(list,T("目标文件夹","Destination folder"));
        var panel=new StackPanel { Spacing=10, Children={ name } };
        var dialog=Dialog(T("移到","Move to"),panel,480,470);
        var cancel=Do(T("取消","Cancel"),()=>dialog.Close());
        cancel.IsCancel=true;
        Target? target=null;
        var move=Do(T("移到这里","Move here"),()=>{ if(target!=null && active()) dialog.Close(target); },true);
        Button? up=null,open=null;
        bool loading=false,closed=false;
        string path=".";
        async Task Load(string relative)
        {
            if (!active() || loading || closed) return;
            loading=true;
            list.IsEnabled=move.IsEnabled=up!.IsEnabled=open!.IsEnabled=false;
            try
            {
                var (chosen,entries)=await Task.Run(()=>
                {
                    var dest=WorkspaceTransfer.Destination(folder,relative);
                    var found=folder.List(relative,token);
                    if (dest!=WorkspaceTransfer.Destination(folder,relative)) throw new IOException();
                    return (dest,found);
                },token);
                if (closed || !active()) return;
                path=relative;
                target=chosen;
                location.Text=(path=="." ? Path.GetFileName(folder.Root) : path) +
                    (entries.Limited ? T("（仅列出部分）"," (partial list)") : "");
                list.ItemsSource=entries.Items.Where(x=>x.Directory && !Path.GetFileName(x.Relative).StartsWith('.')).ToArray();
                list.SelectedIndex=-1;
                move.IsEnabled=!WorkspaceFolder.Paths.Equals(Path.GetDirectoryName(source) is {Length:>0} p ? p : ".",path);
            }
            catch
            {
                if (closed || !active()) return;
                target=null;
                list.ItemsSource=null;
                path=relative;
                location.Text=T("无法打开此目录。","Cannot open this folder.");
            }
            finally
            {
                loading=false;
                if (!closed) { list.IsEnabled=true; up.IsEnabled=path!="."; }
            }
        }
        up=ButtonOf(T("上一级","Up"),()=>Load(Path.GetDirectoryName(path) is {Length:>0} p ? p : "."));
        Task Enter()=>list.SelectedItem is WorkspaceFolder.Item selected ? Load(selected.Relative) : Task.CompletedTask;
        open=ButtonOf(T("打开","Open"),Enter);
        up.IsEnabled=open.IsEnabled=move.IsEnabled=false;
        list.SelectionChanged+=(_,_)=>open.IsEnabled=!loading && list.SelectedItem!=null;
        list.DoubleTapped+=async (_,_)=>await Enter();
        panel.Children.Add(location);
        panel.Children.Add(list);
        panel.Children.Add(new WrapPanel { Children={ up,open,cancel,move } });
        dialog.Opened+=async (_,_)=>await Load(".");
        dialog.Closed+=(_,_)=>closed=true;
        using var reg=token.Register(()=>Dispatcher.UIThread.Post(()=>{ if (dialog.IsVisible) dialog.Close(); }));
        return await dialog.ShowDialog<Target?>(owner);
    }
}
